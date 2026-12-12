module RailsSemanticLogger
  module Metrics
    # Reports how many jobs wait in each of Sidekiq's queues, and for how long, each time that Semantic
    # Logger collects the metrics, as gauges, named as Solid Queue's are (see SolidQueueQueues):
    #
    # * `sidekiq.queue.depth`: the jobs in the queue, by `messaging.destination.name`, the queue. Not
    #   those scheduled, waiting for a retry, or running.
    # * `sidekiq.queue.latency`: how long, in seconds, the oldest of them has waited, as Sidekiq's API
    #   tells: 0 when the queue is empty.
    #
    # Each queue that Sidekiq lists is reported, 0 when it is empty, so that one whose jobs run as soon
    # as they are pushed is shown too.
    #
    # They read Redis through Sidekiq's API, with a command that lists the queues and two for each
    # queue, so they are turned off unless `config.rails_semantic_logger.sidekiq_queue_depth` is true.
    # Read only in Sidekiq's server processes, rather than in every process that pushes jobs, such as
    # each web process: Sidekiq has no process that supervises the others, as Solid Queue has, so each
    # Sidekiq process reads them. Every process reads the same queues: add a gauge's readings of
    # several processes together, and the jobs are counted once for each of them.
    class SidekiqQueues
      DEPTH   = "sidekiq.queue.depth".freeze
      LATENCY = "sidekiq.queue.latency".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[messaging.destination.name].freeze

      # Reports the queues through the logger of Sidekiq, from a Sidekiq server process while it runs,
      # once it has started, from Sidekiq's `config`, as `configure_server` yields it. A process forked
      # from it calls the blocks of its parent, so the observer checks that it runs in the process that
      # started. Semantic Logger asks for them only while a metric appender collects the metrics.
      def self.attach(config)
        observer = nil
        config.on(:startup) do
          require "sidekiq/api"
          observer&.remove
          queues   = new
          pid      = ::Process.pid
          observer = ::Sidekiq.logger.observe_metrics { |metrics| queues.report(metrics) if ::Process.pid == pid }
        end
        config.on(:shutdown) { observer&.remove }
      end

      # Reports the current state of the queues to `metrics`, as Semantic Logger's observe_metrics yields.
      def report(metrics)
        ::Sidekiq::Queue.all.each do |queue|
          dimensions = {"messaging.destination.name" => queue.name}
          metrics.gauge(DEPTH, queue.size, unit: "{job}", dimensions: dimensions)
          metrics.gauge(LATENCY, queue.latency.to_f, unit: "s", dimensions: dimensions)
        end
      end
    end
  end
end
