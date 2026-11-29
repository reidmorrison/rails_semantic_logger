module RailsSemanticLogger
  # Cleans the backtraces of logged exceptions as Rails' own log does, with a Rails backtrace cleaner,
  # such as Rails.backtrace_cleaner: the application's frames, or, when the exception has none, the
  # framework's frames, filtered by the cleaner, as in "actionpack (8.1.4.1) lib/...".
  #
  # Rails' ActionDispatch::ExceptionWrapper#exception_trace falls back the same way. Without the
  # fallback, Semantic Logger would log the whole backtrace unfiltered, with the absolute path of
  # every gem, once the cleaner had left out every frame, as for an
  # ActionController::InvalidAuthenticityToken raised by Rails' own callbacks.
  #
  # Semantic Logger calls it on its appender threads. It keeps no state of its own, and asks the
  # cleaner, whose filters and silencers the application may still change, on every call.
  class BacktraceCleaner
    # Parameters
    #   cleaner: [ActiveSupport::BacktraceCleaner]
    def initialize(cleaner)
      @cleaner = cleaner
    end

    # Returns [Array<String>] the lines of the backtrace to log.
    def clean(backtrace)
      lines = @cleaner.clean(backtrace)
      lines.empty? ? @cleaner.clean(backtrace, :noise) : lines
    end
  end
end
