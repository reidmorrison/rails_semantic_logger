module RailsSemanticLogger
  module Sidekiq
    module Defaults
      # Sidekiq's context of the exception that a job raised, which passed through the job logger.
      JOB_RAISED = "Job raised exception".freeze

      # The message of an exception that Sidekiq reports without a context, such as from its scheduled job poller,
      # from its processors as they fetch jobs, or from a load hook, whose name Sidekiq gives as `hook`.
      NO_CONTEXT = "Sidekiq raised exception".freeze

      # Replaces Sidekiq's default error handler. Its message is Sidekiq's context, such as "Job raised exception",
      # or NO_CONTEXT when Sidekiq gives none, and the rest of the context is its payload.
      #
      # The exception of a job that raised, which Sidekiq reports as "Job raised exception", passed through the job
      # logger, which logs it at :error on its "Completed #perform" entry, so this one is at :info without it (matching
      # upstream Sidekiq's default handler) while that job logger logs failures. Every other exception is logged here,
      # at :error: that of a job while the job logger's perform messages are turned off, or while Sidekiq runs another
      # job logger, those that Sidekiq reports about a job after it ran, such as from a `sidekiq_retries_exhausted`
      # block, and those that it reports outside any job, such as in its scheduled job poller or a lifecycle event,
      # often with no context at all.
      #
      # Sidekiq reports some exceptions about a job, such as "Job raised exception", after the job's logging context
      # has ended, so the entry is tagged with the job's named tags here, as the job logger gives them (an entry
      # reported inside the job's context gets the same tags again).
      #
      # The job's arguments are never logged: neither the `args` of the job, which hold those of an Active Job job
      # even when it sets `log_arguments = false`, nor the raw job of one that Sidekiq could not parse (`jobstr`).
      #
      # Sidekiq 7.1.5+ calls error handlers with its config as a third argument. Earlier 7.x versions pass only two,
      # with the config in the context, as `_config`, which is read from there and never logged. Without either,
      # Sidekiq's default config, as Sidekiq's own default handler reads it.
      ERROR_HANDLER =
        lambda do |ex, ctx, config = nil|
          config ||= ctx[:_config] || ::Sidekiq.default_configuration
          job_hash = ctx[:job]
          klass    = job_hash && (job_hash["wrapped"] || job_hash["class"])
          logger   = klass ? SemanticLogger[klass] : ::Sidekiq.logger
          message  = ctx[:context].presence || NO_CONTEXT
          payload  = Defaults.loggable_context(ctx)
          SemanticLogger.tagged(job_hash ? JobLogger.new(config).tags(job_hash) : {}) do
            # No call site: Sidekiq calls this handler with none of the application's code on the stack.
            if ctx[:context] == JOB_RAISED && Defaults.job_logger_logs_failures?(config)
              logger.info(message: message, payload: payload, call_site: false)
            else
              logger.error(message: message, payload: payload, exception: ex, call_site: false)
            end
          end
        end

      # Returns [Hash|nil] the context that Sidekiq gives the error handler, but for its message (`context`), the
      # job's arguments, the `error_backtrace` of a previous failure (a large compressed blob), and Sidekiq's
      # config (`_config`, before 7.1.5), or nil when nothing else is left.
      def self.loggable_context(ctx)
        loggable       = ctx.except(:context, :jobstr, :_config)
        loggable[:job] = loggable[:job].except("args", "error_backtrace") if loggable[:job].is_a?(Hash)
        loggable.presence
      end

      # Whether the job logger that Sidekiq runs logs a job that raised, with its exception: only this gem's
      # answers, while its perform messages are on.
      def self.job_logger_logs_failures?(config)
        job_logger = config[:job_logger]
        return false unless job_logger.is_a?(Class) && job_logger.method_defined?(:logs_failures?)

        job_logger.new(config).logs_failures?
      end

      # Returns the default error handler after removing it from the supplied list.
      # Returns [nil] when the default handler was not present.
      def self.delete_default_error_handler(error_handlers)
        error_handlers.delete(::Sidekiq::Config::ERROR_HANDLER)
      end
    end
  end
end
