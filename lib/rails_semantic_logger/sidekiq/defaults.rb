module RailsSemanticLogger
  module Sidekiq
    module Defaults
      # Replaces Sidekiq's default error handler. Its message is Sidekiq's context, such as "Job raised exception",
      # and the rest of the context is its payload.
      #
      # The exception of a job that raised is logged at :error by the job logger, on its "Completed #perform" entry,
      # so this one is at :info without it (matching upstream Sidekiq's default handler) while the job logger logs
      # failures. Every other exception is logged here, at :error: that of a job while the job logger's perform
      # messages are turned off, and those that Sidekiq reports outside any job, such as an exception in its scheduled
      # job poller or a lifecycle event, often with no context at all.
      #
      # Sidekiq calls it after the job's logging context has ended, so an entry about a job is tagged with the job's
      # named tags again, such as its `jid`, as the job logger gives them.
      #
      # Sidekiq 7.1.6+ calls error handlers with a third config argument; earlier 7.x versions pass only two.
      ERROR_HANDLER =
        lambda do |ex, ctx, config = nil|
          job_hash   = ctx[:job]
          job_logger = JobLogger.new(config)
          klass      = job_hash && (job_hash["display_class"] || job_hash["wrapped"] || job_hash["class"])
          logger     = klass ? SemanticLogger[klass] : ::Sidekiq.logger
          payload    = ctx.except(:context).presence
          SemanticLogger.tagged(job_hash ? job_logger.tags(job_hash) : {}) do
            # No call site: Sidekiq calls this handler with none of the application's code on the stack.
            if job_hash && job_logger.logs_failures?
              logger.info(message: ctx[:context], payload: payload, call_site: false)
            else
              logger.error(message: ctx[:context], payload: payload, exception: ex, call_site: false)
            end
          end
        end

      # Returns the default error handler after removing it from the supplied list.
      # Returns [nil] when the default handler was not present.
      def self.delete_default_error_handler(error_handlers)
        error_handlers.delete(::Sidekiq::Config::ERROR_HANDLER)
      end
    end
  end
end
