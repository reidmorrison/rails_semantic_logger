module RailsSemanticLogger
  module DelayedJob
    # Prepended to Delayed::Worker by the engine, for what Delayed Job's lifecycle callbacks cannot reach:
    # everything that the worker logs goes through its `say` (and, for a job, `job_say`), which writes
    # text with its values in it: "<time>: [Worker(<name>)] <text>".
    #
    # - `say` logs the text alone, at the level that the worker gives, with the worker's name in the
    #   payload, rather than a timestamp and the name in the message. The text of the worker's own
    #   messages is fixed ("Starting job worker", "Exiting...", "No more jobs available. Exiting"),
    #   except for the summary after each batch of jobs, "<n> jobs processed at <rate> j/s, <m> failed",
    #   which is logged as `Jobs processed`, with the counts in the payload, `processed_jobs` and
    #   `failed_jobs` (not `failed`, which Solid Queue's entries log as a Boolean), and the batch's
    #   duration (see #work_off).
    # - `failed` and `reserve_job`, copies of Delayed Job's, log the exception that a job's failure hook
    #   raised, or that reserving a job raised, as one entry with a fixed message and the exception,
    #   rather than through `say`, with the exception's message in the text, and for a failure hook, its
    #   backtrace as another entry.
    # - `job_say` writes nothing about a job's run that JobLogger logs: the worker's "RUNNING",
    #   "COMPLETED after ..." and "FAILED ..." messages. Any other text, or one about a job that no
    #   JobLogger logs, such as when the application replaced Delayed::Worker.plugins, is logged by
    #   `say`.
    # - `start` adds the server appenders (see RailsSemanticLogger.add_server_appenders) unless the
    #   worker is quiet, in place of the worker printing each message to stdout, which `rake jobs:work`
    #   asks for.
    module Worker
      # The messages that the worker writes about a job's run, which JobLogger logs in their place.
      JOB_RUN_MESSAGES = /\A(RUNNING|COMPLETED|FAILED)\b/

      # The summary that the worker writes after each batch of jobs.
      JOBS_PROCESSED = /\A\d+ jobs processed at /

      def start
        RailsSemanticLogger.add_server_appenders unless @quiet
        super
      end

      # Keeps the counts and duration of the batch, for its summary.
      def work_off(...)
        start  = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = super
        @rails_semantic_logger_batch = {
          result:   result,
          duration: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        }
        result
      end

      def job_say(job, text, level = default_log_level)
        return if JOB_RUN_MESSAGES.match?(text) && JobLogger.current(job)

        super
      end

      def say(text, level = default_log_level)
        level = SemanticLogger.normalize_level(level)
        batch = @rails_semantic_logger_batch if JOBS_PROCESSED.match?(text)
        if batch
          success, failure = batch[:result]
          logger.public_send(
            level,
            message:   "Jobs processed",
            payload:   {worker: name, processed_jobs: success + failure, failed_jobs: failure},
            duration:  batch[:duration],
            call_site: false
          )
        else
          logger.public_send(level, message: text, payload: {worker: name}, call_site: false)
        end
      end

      # A copy of Delayed::Worker#failed (Delayed Job 4.1 and 4.2), which logs the exception of a job's
      # failure hook as one entry, at :error, with the exception, rather than its message, then its
      # backtrace, as two entries of text. Compare it with upstream when Delayed Job changes it:
      #
      #   https://github.com/collectiveidea/delayed_job/blob/master/lib/delayed/worker.rb
      def failed(job)
        self.class.lifecycle.run_callbacks(:failure, self, job) do
          job.hook(:failure)
        rescue StandardError => e
          logger.error(
            message:   "Error when running failure callback",
            payload:   {worker: name},
            exception: e,
            call_site: false
          )
        ensure
          job.destroy_failed_jobs? ? job.destroy : job.fail!
        end
      end

      protected

      # A copy of Delayed::Worker#reserve_job (Delayed Job 4.1 and 4.2), which logs the exception that
      # reserving a job raised as one entry, at the worker's default log level, as Delayed Job logs it,
      # with the exception, rather than its message as text. Compare it with upstream when Delayed Job
      # changes it (see #failed).
      def reserve_job
        job = ::Delayed::Job.reserve(self)
        @failed_reserve_count = 0
        job
      rescue Exception => e # rubocop:disable Lint/RescueException -- as Delayed Job does
        logger.public_send(
          SemanticLogger.normalize_level(default_log_level),
          message:   "Error while reserving job",
          payload:   {worker: name},
          exception: e,
          call_site: false
        )
        ::Delayed::Job.recover_from(e)
        @failed_reserve_count += 1
        raise ::Delayed::FatalBackendError if @failed_reserve_count >= 10

        nil
      end
    end
  end
end
