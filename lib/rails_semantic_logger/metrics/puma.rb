module RailsSemanticLogger
  module Metrics
    # Reports the state of Puma's thread pool each time that Semantic Logger collects the metrics, as
    # up-down counters, in the shape of OpenTelemetry's database connection pool conventions, since none
    # covers a server's threads:
    #
    # * `puma.thread_pool.thread.count`: the threads that Puma has started, by
    #   `puma.thread_pool.thread.state`: `busy` while one handles a request, else `idle`.
    # * `puma.thread_pool.thread.limit`: the most threads that Puma starts, its `max_threads`.
    # * `puma.thread_pool.pending_requests`: the requests that Puma has read, and that wait for a
    #   thread, its `backlog`. Requests that keep waiting mean every thread is busy.
    #
    # Reading Puma's stats, its only public account of its threads, sets back to zero the highest
    # backlog that it has seen since the last reading (`backlog_max`, and `reactor_max`), as each reading
    # does, so another reader of the stats, such as Puma's control app, sees only the highest since
    # this one's.
    #
    # Busy threads are those that Puma could not give a request now: `max_threads` less its
    # `pool_capacity`, as Puma's own `busy_threads` counts the waiting requests too.
    #
    # Enabled by Puma's plugin, `plugin :rails_semantic_logger` in config/puma.rb (see
    # lib/puma/plugin/rails_semantic_logger.rb), which attaches it once Puma has booted, in Puma's own
    # process: the single process, or in cluster mode the master. The master keeps the last reading of
    # each worker, which the worker sends every `worker_check_interval` (5 seconds by default), and
    # reports each one by its `puma.worker.index`. A worker reports nothing, as its own stats are those
    # of the master that forked it.
    class Puma
      THREADS = "puma.thread_pool.thread.count".freeze
      LIMIT   = "puma.thread_pool.thread.limit".freeze
      PENDING = "puma.thread_pool.pending_requests".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[puma.thread_pool.thread.state puma.worker.index].freeze

      # The logger of Puma, whose name is the meter of its metrics. Rails Semantic Logger gives Puma no
      # logger, so this one is Puma's metrics' own.
      def self.logger
        @logger ||= SemanticLogger["Puma"]
      end

      # Reports the thread pools of the server whose stats `launcher` gives, from this process only: a
      # process that Puma forks from it, a worker, calls the blocks of its parent. Attaching it again,
      # as Puma's plugin does once a phased restart has booted, replaces the last one. Semantic Logger
      # asks for them only while a metric appender collects the metrics.
      #
      # Only while the Rails metrics are recorded (see Metrics.attached?), and so in a cluster's master
      # only when it loaded the application before forking its workers, with `preload_app!`, Puma's
      # default when it runs more than one, since a master that never loads it has no metric appender.
      def self.attach(launcher)
        return unless Metrics.attached?

        @observer&.remove
        pid       = ::Process.pid
        @observer = logger.observe_metrics do |metrics|
          new(launcher.stats).report(metrics) if ::Process.pid == pid
        end
      end

      # stats: [Hash] Puma's stats: those of the single process's server, or in cluster mode the
      #   master's, whose `worker_status` holds each worker's.
      def initialize(stats)
        @stats = stats
      end

      # Reports the current state of the thread pools to `metrics`, as Semantic Logger's observe_metrics
      # yields. A worker that has yet to send its first reading is left out.
      def report(metrics)
        workers = @stats[:worker_status]
        return report_pool(metrics, @stats, {}) unless workers

        workers.each do |worker|
          status = worker[:last_status]
          next if status.nil? || status.empty?

          report_pool(metrics, status, {"puma.worker.index" => worker[:index]})
        end
      end

      private

      def report_pool(metrics, status, dimensions)
        limit   = status[:max_threads]
        running = status[:running]
        return unless limit && running && status[:pool_capacity]

        busy = (limit - status[:pool_capacity]).clamp(0, running)
        {"busy" => busy, "idle" => running - busy}.each do |state, count|
          metrics.up_down_counter(THREADS, count,
                                  unit:       "{thread}",
                                  dimensions: dimensions.merge("puma.thread_pool.thread.state" => state))
        end
        metrics.up_down_counter(LIMIT, limit, unit: "{thread}", dimensions: dimensions)
        metrics.up_down_counter(PENDING, status[:backlog] || 0, unit: "{request}", dimensions: dimensions)
      end
    end
  end
end
