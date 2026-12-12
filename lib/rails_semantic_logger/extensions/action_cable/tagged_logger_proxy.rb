# Upstream source for each supported Rails version:
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actioncable/lib/action_cable/connection/tagged_logger_proxy.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actioncable/lib/action_cable/connection/tagged_logger_proxy.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actioncable/lib/action_cable/connection/tagged_logger_proxy.rb
#   Rails 8.2: https://github.com/rails/rails/blob/main/actioncable/lib/action_cable/server/tagged_logger_proxy.rb
#
# Rails 8.2 moved the proxy to ActionCable::Server, and its #tag reads the tags already applied
# through a private `current_tags_for`, which guards the formatter with `respond_to?(:current_tags)`.
# Up to Rails 8.1 #tag reads `logger.formatter.current_tags` itself.
module RailsSemanticLogger
  module ActionCable
    # Rails 8.2 moved the proxy from ActionCable::Connection to ActionCable::Server, as part of
    # the ActionCable::Server::Socket refactor, without leaving a back-compat alias behind.
    # Resolve whichever constant this version of ActionCable ships rather than hard-coding a
    # namespace, so that a `require` of the old path cannot fail the app's boot. See #326.
    TaggedLoggerProxy =
      if defined?(::ActionCable::Server::TaggedLoggerProxy)
        ::ActionCable::Server::TaggedLoggerProxy
      else
        require "action_cable/connection/tagged_logger_proxy"
        ::ActionCable::Connection::TaggedLoggerProxy
      end
  end

  module Extensions
    module ActionCable
      # Prepended to Action Cable's proxy, rather than redefining its methods, which `ruby -w` reports
      # as redefined.
      module TaggedLoggerProxy
        # Mirrors upstream #tag, including the `respond_to?(:tagged)` guard so a
        # target logger without tagging support (e.g. when handed a non-tagged
        # ActiveRecord::Base.logger by the worker pool) simply yields. Diverges in
        # one place: upstream reads the already-applied tags via
        # `logger.formatter.current_tags` (ActiveSupport::TaggedLogging), but
        # Semantic Logger exposes them via `#tags`, so resolve from whichever the
        # target logger supports. See #220.
        def tag(logger, &)
          if logger.respond_to?(:tagged)
            current_tags = tags - applied_tags_for(logger)
            logger.tagged(*current_tags, &)
          else
            yield
          end
        end

        # Upstream defines the severity methods with a single-arg signature
        # (`message = nil`), which discards Semantic Logger's richer payload and
        # exception arguments and raises ArgumentError when they are supplied.
        # These forward the full Semantic Logger signature down to the
        # wrapped logger, while still applying the connection's tags. See #220.
        %i[debug info warn error fatal unknown].each do |severity|
          define_method(severity) do |message = nil, payload = nil, exception = nil, &block|
            tag(@logger) { forward(severity, message, payload, exception, &block) }
          end
        end

        private

        # Only forward the extra payload/exception arguments when the wrapped logger's
        # method can accept them. A standard Ruby Logger (e.g. the one wrapped by
        # ActionCable::Connection::TestCase) only accepts a single `progname` argument
        # and raises ArgumentError given more, so fall back to the single-arg call. See #317.
        def forward(severity, message, payload, exception, &)
          if extended_signature?(@logger, severity)
            @logger.public_send(severity, message, payload, exception, &)
          else
            @logger.public_send(severity, message, &)
          end
        end

        def extended_signature?(logger, severity)
          params = logger.method(severity).parameters
          params.any? { |type, _| type == :rest } || params.count { |type, _| %i[req opt].include?(type) } >= 3
        end

        # Tags already applied to the target logger, so they are not duplicated.
        # Semantic Logger exposes them via `#tags`; ActiveSupport::TaggedLogging
        # via `formatter.current_tags`. Fall back to none when neither is present.
        def applied_tags_for(logger)
          if logger.respond_to?(:tags)
            Array(logger.tags)
          elsif logger.respond_to?(:formatter) && logger.formatter.respond_to?(:current_tags)
            logger.formatter.current_tags
          else
            []
          end
        end
      end
    end
  end
end

RailsSemanticLogger::ActionCable::TaggedLoggerProxy.prepend(RailsSemanticLogger::Extensions::ActionCable::TaggedLoggerProxy)
