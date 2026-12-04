module RailsSemanticLogger
  module Sidekiq
    module Defaults
      # Prevent exception logging during standard error handling since the Job Logger below already logs the exception.
      # Logs the remaining Sidekiq context at :info (matching upstream Sidekiq's default handler) rather than :warn,
      # since the exception itself is already logged at :error by the Job Logger. Its message is Sidekiq's context,
      # such as "Job raised exception", and the rest of the context is its payload. Sidekiq calls it after the job's
      # logging context has ended, so it is tagged with the job's named tags again, such as its `jid`, as the job
      # logger gives them.
      # Sidekiq 7.1.6+ calls error handlers with a third config argument; earlier 7.x versions pass only two.
      ERROR_HANDLER =
        lambda do |_ex, ctx, config = nil|
          unless ctx.empty?
            job_hash = ctx[:job] || {}
            klass    = job_hash["display_class"] || job_hash["wrapped"] || job_hash["class"]
            logger   = klass ? SemanticLogger[klass] : ::Sidekiq.logger
            tags     = ctx[:job] ? JobLogger.new(config).tags(job_hash) : {}
            SemanticLogger.tagged(tags) do
              # No call site: Sidekiq calls this handler with none of the application's code on the stack.
              if ctx[:context]
                logger.info(message: ctx[:context], payload: ctx.except(:context), call_site: false)
              else
                logger.info(ctx.merge(call_site: false))
              end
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
