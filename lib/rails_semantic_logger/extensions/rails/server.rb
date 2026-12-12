# `rails server` calls log_to_stdout when Rails itself logs to stdout (in development unless
# daemonized, or with --log-to-stdout). Rails' own broadcasts a new stdout logger from
# Rails.logger; add the server appenders that the application declared, or the default stdout
# appender, instead.
require "rails"

module Rails
  class Server
    private

    undef_method :log_to_stdout if private_method_defined?(:log_to_stdout)
    def log_to_stdout
      wrapped_app # touch the app so the logger is set up

      RailsSemanticLogger.add_server_appenders
    end
  end
end
