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
    # The worker pool is reported only while the server has connections: it runs no work without one, and
    # asking a server for its pool creates one, threads included, in a process that serves no WebSocket,
    # such as a job worker.
    class ActionCableServer
      CONNECTIONS = "rails.action_cable.connection.count".freeze
      PENDING     = "rails.action_cable.worker_pool.pending_tasks".freeze
      THREADS     = "rails.action_cable.worker_pool.thread.count".freeze
      LIMIT       = "rails.action_cable.worker_pool.thread.limit".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[rails.action_cable.worker_pool.thread.state].freeze

      # Reports the server through the logger of Action Cable, once Action Cable has loaded, which this
      # does not load: an application that does not use Action Cable reports nothing. Semantic Logger
      # asks for them only while a metric appender collects the metrics.
      def self.attach
        ActiveSupport.on_load(:action_cable) do
          ::ActionCable::Server::Base.logger.observe_metrics do |metrics|
            ActionCableServer.new(::ActionCable.server).report(metrics)
          end
        end
      end

      # server: [ActionCable::Server::Base]
      def initialize(server)
        @server = server
      end

      # Reports the current state of the server to `metrics`, as Semantic Logger's observe_metrics yields.
      def report(metrics)
        connections = @server.connections.size
        metrics.up_down_counter(CONNECTIONS, connections, unit: "{connection}")
        report_worker_pool(metrics, @server.worker_pool.executor) if connections.positive?
      end

      private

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
