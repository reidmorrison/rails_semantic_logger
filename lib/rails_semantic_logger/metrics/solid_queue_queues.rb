module RailsSemanticLogger
  module Metrics
    # Reports how many jobs wait in each of Solid Queue's queues, and for how long, each time that
    # Semantic Logger collects the metrics, as gauges:
    #
    # * `solid_queue.queue.depth`: the jobs ready to run, by `messaging.destination.name`, the queue.
    # * `solid_queue.queue.latency`: how long, in seconds, the oldest of them has been ready.
    #
    # A job that is scheduled, blocked by a concurrency limit, or running is not ready. Each queue that
    # Solid Queue lists, those of the jobs it keeps, and each that has had ready jobs since the listing
    # before the last one, reports 0 when it has none, rather than nothing, so that a queue whose jobs
    # run as soon as they are ready is shown, and its last reading does not stay. The queues are listed
    # again every LIST_INTERVAL seconds, so that a queue that is no longer used stops reporting at the
    # first listing after it has neither ready jobs nor any that Solid Queue keeps, such as once its
    # finished jobs are cleared.
    #
    # They read the database, with one query grouped by queue that reads every job ready to run, so a
    # large backlog makes it slower, and every LIST_INTERVAL seconds, the queue names of every job that
    # Solid Queue keeps, which takes longer the more jobs it keeps. So they are turned off unless
    # `config.rails_semantic_logger.solid_queue_queue_depth` is true, and read only in Solid Queue's
    # supervisor, of which a deployment usually runs one for each host, rather than in each of its
    # workers. Every supervisor reads the same queues: add a gauge's readings of several processes
    # together, and the jobs are counted once for each of them.
    class SolidQueueQueues
      DEPTH   = "solid_queue.queue.depth".freeze
      LATENCY = "solid_queue.queue.latency".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[messaging.destination.name].freeze

      # Seconds between the listings of the queues that Solid Queue keeps jobs of.
      LIST_INTERVAL = 300

      # Reports the queues through the logger of Solid Queue, from its supervisor while it runs. Solid
      # Queue forks its workers from the supervisor after it starts, so the observer checks that it runs
      # in the supervisor's own process. A supervisor that stops, such as one that Puma's plugin
      # restarts in the same process, stops reporting them. Semantic Logger asks for them only while a
      # metric appender collects the metrics.
      def self.attach
        observer = nil
        ::SolidQueue.on_start do
          observer&.remove
          queues   = new
          pid      = ::Process.pid
          observer = ::SolidQueue.logger.observe_metrics { |metrics| queues.report(metrics) if ::Process.pid == pid }
        end
        ::SolidQueue.on_stop { observer&.remove }
      end

      # Reports the current state of the queues to `metrics`, as Semantic Logger's observe_metrics yields.
      #
      # Logs no query, as Solid Queue logs none of its polling: one each time the metrics are collected
      # would drown the debug log. Silencing leaves an Active Record logger that has a level of its own
      # unchanged.
      def report(metrics, now: Time.current)
        ready = ::ActiveRecord::Base.logger.silence do
          list(now) if listing_due?(now)
          read
        end
        @known.merge(ready.keys)
        @ready = ready.keys
        @known.each do |queue|
          count, oldest = ready.fetch(queue, [0, nil])
          dimensions    = {"messaging.destination.name" => queue}
          metrics.gauge(DEPTH, count, unit: "{job}", dimensions: dimensions)
          metrics.gauge(LATENCY, oldest ? [now - oldest, 0].max.to_f : 0.0, unit: "s", dimensions: dimensions)
        end
      end

      private

      # Whether to list the queues again: at the first reading, then every LIST_INTERVAL seconds.
      def listing_due?(now)
        @listed_at.nil? || now - @listed_at >= LIST_INTERVAL
      end

      # Lists the queues that Solid Queue keeps jobs of, which reads every queue name of its jobs table,
      # replacing those known: a queue that it no longer lists, and that has no ready jobs, stops
      # reporting. One that had ready jobs at the last reading is kept until the next listing, so that
      # it reports 0 until then, rather than leave its last reading. Raises before changing
      # them, when listing fails, so that it is tried at the next reading.
      def list(now)
        @known     = Set.new(::SolidQueue::Queue.all.map(&:name)).merge(@ready || [])
        @listed_at = now
      end

      # Returns [Hash<String, Array(Integer, Time)>] by queue name, how many jobs are ready, and when the
      # oldest of them became ready. Active Record returns the connection once the query ends, as the
      # thread that collects the metrics holds none.
      def read
        execution = ::SolidQueue::ReadyExecution
        created   = execution.type_for_attribute("created_at")
        execution.group(:queue_name).
          pluck(:queue_name, Arel.sql("COUNT(*)"), Arel.sql("MIN(created_at)")).
          to_h { |queue, count, oldest| [queue, [count.to_i, created.deserialize(oldest)]] }
      end
    end
  end
end
