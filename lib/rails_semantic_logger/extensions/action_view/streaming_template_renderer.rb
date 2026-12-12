# Log actual exceptions, not a string representation.
#
# From Rails 8.2, Rails' own method reports the exception to Active Support's error reporter instead of
# logging it. This one then reports it too, as Rails does, so that the application's error service
# still receives it.
require "action_view/renderer/streaming_template_renderer"

module ActionView
  class StreamingTemplateRenderer
    class Body
      # Whether Rails' own method reports the exception.
      SEMANTIC_LOGGER_REPORTS_ERROR = ::ActionView.gem_version >= Gem::Version.new("8.2.0.alpha")
      private_constant :SEMANTIC_LOGGER_REPORTS_ERROR

      private

      undef_method :log_error
      def log_error(exception)
        logger = ActionView::Base.logger
        logger.fatal(
          exception: exception,
          call_site: RailsSemanticLogger.exception_call_site(exception, ::Rails.backtrace_cleaner, logger, :fatal)
        )
        ActiveSupport.error_reporter&.report(exception) if SEMANTIC_LOGGER_REPORTS_ERROR
      end
    end
  end
end
