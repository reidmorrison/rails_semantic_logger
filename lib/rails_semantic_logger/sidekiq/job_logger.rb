module RailsSemanticLogger
  module Sidekiq
    class JobLogger
      # Job attributes copied into the logging context, matching Sidekiq's own defaults.
      # Sidekiq 8 makes this configurable via `config[:logged_job_attributes]`.
      DEFAULT_LOGGED_JOB_ATTRIBUTES = %w[bid tags].freeze

      class << self
        attr_writer :perform_messages, :metrics

        # Whether Sidekiq treats Sidekiq::JobRetry::Skip as a job that did not fail: from 7.3, which raises
        # Sidekiq::JobRetry::Handled, rather than Skip, in place of a job error that it will retry.
        def skip_is_not_failure?
          return @skip_is_not_failure if instance_variable_defined?(:@skip_is_not_failure)

          @skip_is_not_failure = Gem::Version.new(::Sidekiq::VERSION) >= Gem::Version.new("7.3")
        end

        # Whether to record the job metrics. The engine sets it from config.rails_semantic_logger.metrics.
        def metrics
          instance_variable_defined?(:@metrics) ? @metrics : true
        end

        def perform_messages
          instance_variable_defined?(:@perform_messages) ? @perform_messages : true
        end
      end

      # Sidekiq before 7.3 passes its logger, whereas 7.3 and later pass its config, from which it reads
      # `skip_default_job_logging` (Sidekiq 7.3+) and `logged_job_attributes` (Sidekiq 8+).
      def initialize(arg = nil)
        @config = arg if arg.respond_to?(:[])
      end

      # How long a job waited in its queue, from when it was enqueued until it started: no OpenTelemetry
      # semantic convention covers it, so it is named after the system, Sidekiq.
      QUEUE_DURATION = "sidekiq.queue.duration".freeze

      # A job's `enqueued_at` from this is in milliseconds since the epoch, and below it in seconds,
      # whatever its type: Sidekiq 8 writes milliseconds as an Integer, Sidekiq 7 seconds as a Float, and
      # a client in another language may write either as either. That many seconds is the year 5138,
      # and that many milliseconds 1973.
      ENQUEUED_AT_MILLISECONDS_FROM = 100_000_000_000

      # How long a job ran: OpenTelemetry's messaging convention for processing a message.
      PROCESS_DURATION = "messaging.process.duration".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[
        messaging.system.name messaging.destination.name messaging.operation.name sidekiq.job.class
        error.type
      ].freeze

      def call(item, queue, &block)
        klass  = item["wrapped"] || item["class"]
        logger = klass ? SemanticLogger[klass] : ::Sidekiq.logger

        SemanticLogger.tagged(queue: queue) do
          # Nil unless the metrics are on and a metric appender collects them, so that the job's metrics
          # then cost nothing.
          dimensions = {"messaging.system.name" => "sidekiq", "messaging.destination.name" => queue} if record_metrics?
          latency    = job_latency_ms(item) if dimensions
          metrics_logger.time(QUEUE_DURATION, duration: latency, dimensions: dimensions) if latency
          logger.info("Start #perform", call_site: false) if perform_messages_enabled?

          process(logger, klass, dimensions, &block)
        end
      end

      def prepare(job_hash, &block)
        level = job_hash["log_level"]
        if level
          SemanticLogger.silence(level) do
            SemanticLogger.tagged(tags(job_hash), &block)
          end
        else
          SemanticLogger.tagged(tags(job_hash), &block)
        end
      end

      # Whether it logs a job that raised, with its exception: unless its perform messages are turned off.
      def logs_failures?
        perform_messages_enabled?
      end

      # Returns [Hash] the named tags of every entry logged about the job: its `jid`, its `class` (the
      # class that Active Job wraps, if any), and for a job that Active Job wraps, its Active Job
      # `job_id`, the job attributes that `logged_job_attributes` lists, and its `queue`. Sidekiq's own
      # entries about an Active Job job then have the id that Active Job's entries have, too.
      def tags(job_hash)
        h = {jid: job_hash["jid"], class: job_hash["wrapped"] || job_hash["class"]}
        job_id = active_job_id(job_hash)
        h[:job_id] = job_id if job_id
        logged_job_attributes.each do |attr|
          h[attr.to_sym] = job_hash[attr] if job_hash.key?(attr)
        end
        h[:queue] = job_hash["queue"] if job_hash["queue"]
        h
      end

      private

      # Runs the job, and records how long it ran whether or not it is logged: the settings that turn
      # off the perform messages are about logging. Records nothing when the dimensions are nil: no
      # metric was collected when the job started, which decides for the whole job.
      #
      # Sidekiq's logger times the job, and asks for its dimensions once it has ended, with the
      # exception it raised, if any.
      #
      # A job that Sidekiq skipped did not fail (Sidekiq::Metrics does not count it as failed), so the
      # Skip is rescued inside the timed block, which then ends normally: Semantic Logger would add an
      # error.type if the block raised. The Skip is raised again after timing, as Sidekiq's processor
      # needs it to acknowledge the job. A job stopped by Sidekiq::Shutdown keeps its error.type, as
      # Sidekiq::Metrics counts it as failed.
      def process(logger, klass, dimensions, &block)
        return perform(logger, &block) unless dimensions

        skipped = nil
        result  = metrics_logger.time(
          PROCESS_DURATION,
          dimensions: ->(_result, error) { process_dimensions(dimensions, klass, error) }
        ) do
          perform(logger, &block)
        rescue StandardError => e
          raise unless skipped?(e)

          skipped = e
          nil
        end
        raise(skipped) if skipped

        result
      end

      # Runs the job, logging it unless perform messages are turned off: "Completed #perform" at :info,
      # with how long it ran as the entry's duration, and the time that the process spent in garbage
      # collection meanwhile as its `gc_time`, or at :error with the exception that the job
      # raised, not Sidekiq::JobRetry::Handled, which Sidekiq raises in its place when it will retry the
      # job. A job that Sidekiq skipped, or stopped as it shut down, did not fail, and Sidekiq reports
      # neither to its error handlers: it is logged at :info, without an exception, as
      # "Interrupted #perform" when Sidekiq interrupted an iterable job and re-queued it, or stopped the
      # job as it shut down, and otherwise as "Skipped #perform".
      #
      # Only an exception from the job is rescued: one from logging its completion is not the job's.
      def perform(logger)
        return (yield if block_given?) unless perform_messages_enabled?

        stopwatch = RailsSemanticLogger::Stopwatch.new
        begin
          result = yield if block_given?
        rescue Exception => e # rubocop:disable Lint/RescueException -- raised again, as Sidekiq does
          log_failure(logger, e, stopwatch)
          raise
        end
        logger.info(message: "Completed #perform", **timing(stopwatch))
        result
      end

      def log_failure(logger, error, stopwatch)
        if interruption?(error)
          logger.info(message: "Interrupted #perform", **timing(stopwatch))
        elsif skipped?(error)
          logger.info(message: "Skipped #perform", **timing(stopwatch))
        else
          logger.error(message: "Completed #perform", exception: job_error(error), **timing(stopwatch))
        end
      end

      # The fields of an entry about the job's end: how long it ran as its duration, the time that the
      # process spent in garbage collection meanwhile in its payload, and no call site, as no application
      # code is on the stack.
      def timing(stopwatch)
        {duration: stopwatch.duration, payload: {gc_time: stopwatch.gc_time}, call_site: false}
      end

      # The job's class is in Sidekiq's own namespace, as OpenTelemetry's messaging conventions require
      # of an attribute specific to one system.
      #
      # Gives the error.type itself, which Semantic Logger keeps: for a job that Sidekiq will retry, the
      # exception that ends the block is Sidekiq::JobRetry::Handled, not the one the job raised.
      def process_dimensions(dimensions, klass, error)
        process = dimensions.merge("messaging.operation.name" => "process")
        process["sidekiq.job.class"] = klass if klass
        # An anonymous exception class has no name: OpenTelemetry's fallback for an unknown error.
        process["error.type"] = job_error(error).class.name || "_OTHER" if error
        process
      end

      # The exception the job raised. When Sidekiq will retry the job, its retrier catches that exception
      # and raises Sidekiq::JobRetry::Handled in its place, from the rescue, so it is the cause.
      def job_error(error)
        handled = defined?(::Sidekiq::JobRetry::Handled) && error.is_a?(::Sidekiq::JobRetry::Handled)
        handled && error.cause ? error.cause : error
      end

      # Whether Sidekiq skipped the job: from Sidekiq 7.3, Sidekiq::JobRetry::Skip means that whatever
      # raised it handled the job, such as by re-queuing an iterable job that Sidekiq interrupted at a
      # deploy, so Sidekiq's processor does not report it, and Sidekiq::Metrics does not count it as
      # failed, whatever its cause. Before 7.3, Sidekiq raised Skip in place of every job error that it
      # will retry, so a Skip is then a failure. Only Sidekiq's server loads JobRetry.
      def skipped?(error)
        defined?(::Sidekiq::JobRetry::Skip) && error.is_a?(::Sidekiq::JobRetry::Skip) && self.class.skip_is_not_failure?
      end

      # Whether Sidekiq stopped the job before it ended: it shut down while the job ran
      # (Sidekiq::Shutdown, which leaves the job to be fetched again), or it interrupted an iterable job,
      # and re-queued it (a Skip that Sidekiq::Job::Interrupted caused, from Sidekiq 7.3).
      def interruption?(error)
        return true if error.is_a?(::Sidekiq::Shutdown)

        skipped?(error) && defined?(::Sidekiq::Job::Interrupted) && error.cause.is_a?(::Sidekiq::Job::Interrupted)
      end

      # The logger that records the job metrics: Sidekiq's, the instance that the engine gave Sidekiq,
      # through which Sidekiq's own entries are logged, and whose name is the meter
      # of every job's metrics, with the job's class as a dimension. Not the job's logger, which logs
      # its entries: one meter for each job class would split each metric across them.
      def metrics_logger
        ::Sidekiq.logger
      end

      # Whether to record the job metrics: they are turned on, and a metric appender collects them.
      def record_metrics?
        self.class.metrics && metrics_logger.collecting_metrics?
      end

      def perform_messages_enabled?
        return false if @config && @config[:skip_default_job_logging]

        self.class.perform_messages != false
      end

      # The Active Job job_id of a job that Active Job wraps: Sidekiq's Active Job adapter enqueues the
      # serialized job as the only argument, as Sidekiq's own API reads it. None for a job whose
      # arguments Sidekiq Enterprise encrypts, as the id is then in the encrypted argument.
      def active_job_id(job_hash)
        return unless job_hash["wrapped"]

        serialized = Array(job_hash["args"]).first
        serialized["job_id"] if serialized.is_a?(Hash)
      end

      def logged_job_attributes
        (@config && @config[:logged_job_attributes]) || DEFAULT_LOGGED_JOB_ATTRIBUTES
      end

      # Never negative: the clock of the host that enqueued the job can be ahead of this one's, and a
      # negative duration is not a latency. Nil unless the job's `enqueued_at` is a number.
      def job_latency_ms(job)
        enqueued_at = job && job["enqueued_at"]
        return unless enqueued_at.is_a?(Numeric)

        enqueued_ms = enqueued_at < ENQUEUED_AT_MILLISECONDS_FROM ? enqueued_at * 1000 : enqueued_at
        [Process.clock_gettime(Process::CLOCK_REALTIME, :float_millisecond) - enqueued_ms, 0.0].max
      end
    end
  end
end
