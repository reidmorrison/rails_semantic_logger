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
    #   which is logged as `Jobs processed`, with the counts in the payload and the batch's duration
    #   (see #work_off). Its errors that come with no exception, while reserving a job or running a
    #   job's failure hook, keep their text, since only it holds the error.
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
            payload:   {worker: name, processed: success + failure, failed: failure},
            duration:  batch[:duration],
            call_site: false
          )
        else
          logger.public_send(level, message: text, payload: {worker: name}, call_site: false)
        end
      end
    end
  end
end
