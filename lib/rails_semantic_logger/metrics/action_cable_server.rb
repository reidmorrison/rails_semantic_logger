module RailsSemanticLogger
  module Metrics
    # Reports the state of the Action Cable server of this process each time that Semantic Logger collects
    # the metrics, as up-down counters, which can be added across processes:
    #
    # * `rails.action_cable.connection.count`: the WebSocket connections open to this server.
    # * `rails.action_cable.worker_pool.pending_tasks`: the work that waits for a thread of the
    #   server's worker pool, such as an action that a client asked for, or a message to send it: work
    #   that keeps waiting means the pool is too small, or its threads too slow.
    # * `rails.action_cable.worker_pool.thread.count`: the threads of the worker pool, by
    #   `rails.action_cable.worker_pool.thread.state`, `busy` or `idle`.
    # * `rails.action_cable.worker_pool.thread.limit`: the most threads that the pool starts,
    #   `config.action_cable.worker_pool_size`.
    #
    # No OpenTelemetry convention covers WebSocket servers, so they are named under `rails.action_cable`,
    # and in the shape of its database connection pool conventions, such as `db.client.connection.count`.
    #
    # Rails builds the server (`ActionCable.server`) and its list of connections on first use, without a
    # lock, so the thread that collects the metrics must never be the one to build them: two threads
    # that build them at once each get their own, and one is thrown away with what was added to it. So
    # each server registers its own observer as it is built (see Built), in the thread that builds it,
    # and asks for its connections there, so that the list exists before any other thread can see the
    # server. Until a server is built, nothing is reported. The engine attaches it as the logger is
    # initialized, before the application's initializers, so that a server that one builds reports too.
    #
    # The worker pool is reported only while the server has connections: it runs no work without one, and
    # asking a server for its pool creates one, threads included, in a process that serves no WebSocket,
    # such as a job worker. A server with a connection usually has its pool already, which it builds under
    # its own lock: Rails 7.2 to 8.1's connection asks the server for it as it is built, and Rails 8.2's
    # socket asks the server's WebSocket server, which holds the pool from Rails 8.2, as it is built,
    # before it adds its connection. One without a pool, as on Rails 7.2 to 8.1 after
    # `ActionCable.server.restart`, which keeps listing the connections that it closed, builds a new one
    # as it is read, under that lock. From Rails 8.2 the pool belongs to the server's WebSocket server,
    # which the application can replace (`config.action_cable.websocket_server`) with one that has no
    # pool: then only the connections are reported.
    class ActionCableServer
      CONNECTIONS = "rails.action_cable.connection.count".freeze
      PENDING     = "rails.action_cable.worker_pool.pending_tasks".freeze
      THREADS     = "rails.action_cable.worker_pool.thread.count".freeze
      LIMIT       = "rails.action_cable.worker_pool.thread.limit".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[rails.action_cable.worker_pool.thread.state].freeze

      # Has each Action Cable server built from now on report itself (see Built), once Action Cable has
      # loaded, which this does not load: an application that does not use Action Cable reports nothing.
      # Called once, by the engine, unless `config.rails_semantic_logger.metrics` is false.
      def self.attach
        ActiveSupport.on_load(:action_cable) { ::ActionCable::Server::Base.prepend(Built) }
      end

      @mutex = Mutex.new

      # Reports `server` each time that the metrics are collected, through its logger, in place of the
      # server registered before it: only the most recently built server reports, as in tests. So an
      # application that builds a second server beside `ActionCable.server` stops reporting
      # `ActionCable.server`.
      # Called by the server as it is built, in the thread that builds it. Semantic Logger asks for them
      # only while a metric appender collects the metrics.
      #
      # A process forked after the server was built, such as each worker of Puma in cluster mode with
      # preload_app!, whose routes build the server in the master, inherits the block and its own copy
      # of the server, which it serves, so each process reports its own. A process forked from one that
      # already has connections, as Puma's fork_worker forks its workers from the first, inherits copies
      # of them too, whose threads did not survive the fork and which nothing ever closes: it notes them
      # as it forks (see .forked, called from Ruby's Process._fork, see AfterFork), and reports only the
      # connections that it opened itself.
      def self.observe(server)
        # Has the server build its list now, in the thread that builds it, for the collecting thread to read.
        server.connections
        @mutex.synchronize do
          @observer&.remove
          @server    = server
          @inherited = {}.compare_by_identity
          @observer  = server.logger.observe_metrics { |metrics| new(server, @inherited).report(metrics) }
          ::Process.singleton_class.prepend(AfterFork) unless ::Process.singleton_class < AfterFork
        end
      end

      # Called in a process just forked, where no other thread runs: notes the connections that it
      # inherited from its parent, by identity, which it does not serve.
      def self.forked
        @mutex     = Mutex.new
        inherited  = {}.compare_by_identity
        @server&.connections&.each { |connection| inherited[connection] = true }
        @inherited = inherited
      end

      # Prepended to Process's singleton class, the hook that Ruby offers for every fork from Ruby 3.1:
      # calls .forked in the child.
      module AfterFork
        def _fork
          pid = super
          ActionCableServer.forked if pid.zero?
          pid
        end
      end

      # Prepended to ActionCable::Server::Base, so that each server registers its own observer as it is
      # built.
      module Built
        def initialize(...)
          super
          ActionCableServer.observe(self)
        end
      end

      # server:    [ActionCable::Server::Base]
      # inherited: [Hash] the connections that this process inherited as it was forked, by identity.
      def initialize(server, inherited = {})
        @server    = server
        @inherited = inherited
      end

      # Reports the current state of the server to `metrics`, as Semantic Logger's observe_metrics yields.
      def report(metrics)
        list        = @server.connections
        connections = @inherited.empty? ? list.size : list.count { |connection| !@inherited.key?(connection) }
        metrics.up_down_counter(CONNECTIONS, connections, unit: "{connection}")
        return unless connections.positive?

        pool = worker_pool
        report_worker_pool(metrics, pool.executor) if pool
      end

      private

      # Returns the server's worker pool, or nil when its WebSocket server has none. Rails 8.2 moved the
      # pool to the server's WebSocket server, and deprecated the server's own #worker_pool.
      def worker_pool
        return @server.worker_pool unless @server.respond_to?(:websocket_server)

        websocket_server = @server.websocket_server
        websocket_server.worker_pool if websocket_server.respond_to?(:worker_pool)
      end

      # The pool is a Concurrent::ThreadPoolExecutor, each of whose readings takes its lock for a moment.
      def report_worker_pool(metrics, executor)
        busy = executor.active_count
        metrics.up_down_counter(PENDING, executor.queue_length, unit: "{task}")
        {"busy" => busy, "idle" => [executor.length - busy, 0].max}.each do |state, count|
          metrics.up_down_counter(THREADS, count,
                                  unit:       "{thread}",
                                  dimensions: {"rails.action_cable.worker_pool.thread.state" => state})
        end
        metrics.up_down_counter(LIMIT, executor.max_length, unit: "{thread}")
      end
    end
  end
end
