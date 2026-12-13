module RailsSemanticLogger
  module DelayedJob
    # Logs each job that a Delayed Job worker runs, and records its metrics, as Sidekiq's job logger
    # does for Sidekiq: in place of the text that Delayed::Worker writes about the job's run
    # ("Job <name> (id=<id>) (queue=<queue>) RUNNING", "COMPLETED after <seconds>", "FAILED (<n> prior
    # attempts) with <class>: <message>", "FAILED permanently because of <n> consecutive failures" and
    # "FAILED permanently with <class>: <message>"), entries with fixed messages: `Start #perform`,
    # `Completed #perform` with the job's duration and, as its `gc_time`, the time that the process spent
    # in garbage collection meanwhile, or at :error with the exception that the job raised,
    # and `Failed permanently` when Delayed Job gives up on the job.
    #
    # The two entries about a failure name the job's `attempts`: the attempts that Delayed Job has
    # counted, this one included. A job whose payload could not be loaded, which Delayed Job fails
    # without counting the attempt, has only those before it: 0 unless an earlier attempt failed.
    #
    # Every entry logged while the job runs, its own and those that the job logs itself, has the named
    # tags `job_class`, `job_id` and `queue`, the names that Active Job and the Logs dashboard use. For a
    # job that Active Job wraps, `job_class` is the class of the Active Job job and `job_id` its Active
    # Job id, which Active Job's own tags inside the job repeat, and `provider_job_id` the id of the
    # Delayed Job job, which Active Job's enqueue entry names the same way: either id finds every entry
    # about the job. A Delayed Job id is tagged as a String, as Active Job's and Sidekiq's ids are, so
    # that a store that maps the fields of every entry to one type each accepts all of them.
    #
    # Delayed::Plugin wires one instance to each job that a worker runs (see Plugin), from the worker's
    # `perform` callback, which wraps the whole run, until the job has been rescheduled, destroyed or
    # failed. A job that Delayed Job runs at once, as it does while `Delayed::Worker.delay_jobs` is
    # false, is not run by a worker, and is not logged, as Delayed Job does not log it either.
    #
    # Its entries and metrics go through Delayed::Worker.logger, the one instance that the engine gives
    # Delayed Job, whose level silences the entries, and whose name is the meter of the metrics.
    class JobLogger
      # How long a job waited to run, from when it was due (its `run_at`, the time that it was enqueued
      # or scheduled for, or rescheduled to after a failure) until a worker started it: no OpenTelemetry
      # semantic convention covers it, so it is named after the system, Delayed Job.
      QUEUE_DURATION = "delayed_job.queue.duration".freeze

      # How long a job ran: OpenTelemetry's messaging convention for processing a message.
      PROCESS_DURATION = "messaging.process.duration".freeze

      # OpenTelemetry has no well-known value for Delayed Job, so it is named as the gem is.
      SYSTEM = "delayed_job".freeze

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[
        messaging.system.name messaging.destination.name messaging.operation.name delayed_job.job.class
        error.type
      ].freeze

      # The fiber-local variable that holds the job logger of the job that runs.
      CURRENT = :rails_semantic_logger_delayed_job
      private_constant :CURRENT

      class << self
        attr_writer :metrics

        # Whether to record the job metrics. The engine sets it from config.rails_semantic_logger.metrics.
        def metrics
          instance_variable_defined?(:@metrics) ? @metrics : true
        end

        # Logs the job that the worker runs in the block, which a worker's `perform` callback wraps. The
        # job logger is the current one of this fiber while the job runs, so that the callbacks nested in
        # the run, such as `failure`, can find it.
        def perform(worker, job, &)
          job_logger = new(worker, job)
          previous   = Thread.current[CURRENT]
          Thread.current[CURRENT] = job_logger
          job_logger.perform(&)
        ensure
          Thread.current[CURRENT] = previous
        end

        # Returns [JobLogger|nil] the job logger of the job, while a worker runs it in this fiber.
        def current(job)
          job_logger = Thread.current[CURRENT]
          job_logger if job_logger&.logs?(job)
        end
      end

      def initialize(worker, job)
        @worker = worker
        @job    = job
      end

      # Whether it logs this job.
      def logs?(job)
        @job.equal?(job)
      end

      # Delayed Job gives up on the job: it has failed as many times as it may, or it cannot be loaded.
      # Logged once the run ends, after the failure of its last attempt.
      def failed_permanently
        @failed_permanently = true
      end

      # Runs the job within its named tags, logs its start and its end, and records its metrics.
      #
      # The worker rescues whatever the job raises, and keeps it as the job's `error`, so that the job
      # ended with an error when it has one once the run ends. The run's duration then includes the time
      # that Delayed Job took to reschedule or fail the job, as Delayed Job's own "COMPLETED after" includes
      # the time it took to destroy the job.
      #
      # A run that raises, as when the worker cannot save the job that it reschedules, or another
      # plugin's callback raises, still logs its end, with the job's own error if it has one, else what
      # the run raised, since Delayed Job's own text about the job's failure is not written.
      def perform
        SemanticLogger.tagged(tags) do
          record_wait
          logger.public_send(info_level, message: "Start #perform", call_site: false)
          stopwatch = RailsSemanticLogger::Stopwatch.new
          begin
            result = yield
          rescue Exception => e # rubocop:disable Lint/RescueException -- raised again
            log_end(stopwatch, e)
            raise
          end
          log_end(stopwatch)
          result
        end
      end

      private

      attr_reader :worker, :job

      def log_end(stopwatch, raised = nil)
        error    = job.error || raised
        duration = stopwatch.duration
        gc_time  = stopwatch.gc_time
        record_process(duration, error)
        unless error
          logger.public_send(
            info_level,
            message:   "Completed #perform",
            payload:   {gc_time: gc_time},
            duration:  duration,
            call_site: false
          )
          return
        end

        logger.error(
          message:   "Completed #perform",
          payload:   {attempts: job.attempts, gc_time: gc_time},
          exception: error,
          duration:  duration,
          call_site: false
        )
        return unless @failed_permanently

        logger.error(message: "Failed permanently", payload: {attempts: job.attempts}, call_site: false)
      end

      # Returns [Hash] the named tags of every entry logged while the job runs.
      def tags
        tags = {job_class: job_class}
        if active_job_data
          tags[:job_id]          = active_job_data["job_id"]
          tags[:provider_job_id] = job.id&.to_s
        else
          tags[:job_id] = job.id&.to_s
        end
        tags[:queue] = job.queue if job.queue
        tags.compact
      end

      # The name of the job: the class of the Active Job job that it wraps, the class and method of a
      # method that Delayed Job runs, such as `User#send_welcome` from `user.delay.send_welcome`, as its
      # Delayed::PerformableMethod is the same class for every method, and otherwise the class of the
      # job, not its `display_name`, which Active Job's wrapper fills with the job's id and arguments.
      #
      # A job whose payload cannot be loaded has the class that its handler names, as Delayed Job's own
      # `name` reads it, if any. A job whose payload fails to load for any other reason, such as a lost
      # database connection, has none, as Delayed Job's `name` fails the same way: the worker's run then
      # decides what happens to the job.
      def job_class
        return @job_class if instance_variable_defined?(:@job_class)

        @job_class =
          begin
            object = job.payload_object
            if active_job_data
              active_job_data["job_class"]
            elsif object.is_a?(::Delayed::PerformableMethod)
              object.display_name
            else
              object.class.name
            end
          rescue StandardError
            handler_class
          end
      end

      def handler_class
        job.name
      rescue StandardError
        nil
      end

      # The serialized Active Job job that the job wraps, if any: Active Job's Delayed Job adapter enqueues
      # it in a JobWrapper, as its `job_data`. Not a method that Delayed Job runs, whose
      # Delayed::PerformableMethod answers for its object, such as a record with a `job_data` attribute.
      def active_job_data
        return @active_job_data if instance_variable_defined?(:@active_job_data)

        @active_job_data =
          begin
            object = job.payload_object
            data   = object.job_data if !object.is_a?(::Delayed::PerformableMethod) && object.respond_to?(:job_data)
            data if data.is_a?(Hash) && data.key?("job_class")
          rescue StandardError
            nil
          end
      end

      # The level at which the worker logs a job's run, Delayed::Worker.default_log_level, :info unless
      # the application changed it.
      def info_level
        SemanticLogger.normalize_level(worker.default_log_level)
      end

      # Records how long the job waited, never negative, as the clock of the host that enqueued it can be
      # ahead of this one's.
      def record_wait
        return unless record_metrics? && job.run_at

        logger.time(QUEUE_DURATION, duration: [(Time.now - job.run_at) * 1000, 0].max, dimensions: dimensions)
      end

      # Gives the error.type itself: the class of the exception that the job raised. An anonymous
      # exception class has no name: OpenTelemetry's fallback for an unknown error.
      def record_process(duration, error)
        return unless record_metrics?

        process = dimensions.merge("messaging.operation.name" => "process")
        process["delayed_job.job.class"] = job_class if job_class
        process["error.type"]            = error.class.name || "_OTHER" if error
        logger.time(PROCESS_DURATION, duration: duration, dimensions: process)
      end

      def dimensions
        dimensions = {"messaging.system.name" => SYSTEM}
        dimensions["messaging.destination.name"] = job.queue if job.queue
        dimensions
      end

      # Whether to record the job metrics: they are turned on, and a metric appender collects them.
      def record_metrics?
        self.class.metrics && logger.collecting_metrics?
      end

      # Delayed Job's logger, the instance that the engine gave it.
      def logger
        ::Delayed::Worker.logger
      end
    end
  end
end
