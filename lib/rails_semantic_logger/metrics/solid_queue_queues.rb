module RailsSemanticLogger
  module Metrics
    # Reports how many jobs wait in each of Solid Queue's queues, and for how long, each time that
    # Semantic Logger collects the metrics, as gauges:
    #
    # * `solid_queue.queue.depth`: the jobs ready to run, by `messaging.destination.name`, the queue.
    # * `solid_queue.queue.latency`: how long, in seconds, the oldest of them has been ready.
    #
    # A job that is scheduled, blocked by a concurrency limit, or running is not ready. A queue that has
    # had ready jobs reports 0 once it has none, rather than nothing, so that its last reading does not
    # stay.
    #
    # They read the database, with one query grouped by queue, so they are turned off unless
    # `config.rails_semantic_logger.solid_queue_queue_depth` is true, and read only in Solid Queue's
    # supervisor, of which a deployment usually runs one for each host, rather than in each of its
    # workers. Every supervisor reads the same queues: add a gauge's readings of several processes
    # together, and the jobs are counted once for each of them.
    class SolidQueueQueues
      DEPTH   = "solid_queue.queue.depth".freeze
      LATENCY = "solid_queue.queue.latency".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[messaging.destination.name].freeze

      # Reports the queues through the logger of Solid Queue, from its supervisor once it starts. Solid
      # Queue forks its workers from the supervisor after it starts, so the observer checks that it runs
      # in the supervisor's own process. Semantic Logger asks for them only while a metric appender
      # collects the metrics.
      def self.attach
        ::SolidQueue.on_start do
          queues = new
          pid    = ::Process.pid
          ::SolidQueue.logger.observe_metrics { |metrics| queues.report(metrics) if ::Process.pid == pid }
        end
      end

      def initialize
        @known = Set.new
      end

      # Reports the current state of the queues to `metrics`, as Semantic Logger's observe_metrics yields.
      def report(metrics, now: Time.current)
        ready = read
        @known.merge(ready.keys)
        @known.each do |queue|
          count, oldest = ready.fetch(queue, [0, nil])
          dimensions    = {"messaging.destination.name" => queue}
          metrics.gauge(DEPTH, count, unit: "{job}", dimensions: dimensions)
          metrics.gauge(LATENCY, oldest ? [now - oldest, 0].max.to_f : 0.0, unit: "s", dimensions: dimensions)
        end
      end

      private

      # Returns [Hash<String, Array(Integer, Time)>] by queue name, how many jobs are ready, and when the
      # oldest of them became ready. Logs no query, as Solid Queue logs none of its polling: one each
      # time the metrics are collected would drown the debug log. Silencing leaves an Active Record
      # logger that has a level of its own unchanged. Active Record returns the connection once the
      # query ends, as the thread that collects the metrics holds none.
      def read
        execution = ::SolidQueue::ReadyExecution
        created   = execution.type_for_attribute("created_at")
        ::ActiveRecord::Base.logger.silence do
          execution.group(:queue_name).
            pluck(:queue_name, Arel.sql("COUNT(*)"), Arel.sql("MIN(created_at)")).
            to_h { |queue, count, oldest| [queue, [count.to_i, created.deserialize(oldest)]] }
        end
      end
    end
  end
end
