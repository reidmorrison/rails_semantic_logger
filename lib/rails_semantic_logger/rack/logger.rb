require "active_support/core_ext/time/conversions"
require "active_support/core_ext/object/blank"
require "active_support/log_subscriber"
require "rack/body_proxy"

module RailsSemanticLogger
  module Rack
    class Logger < ActiveSupport::LogSubscriber
      class << self
        attr_reader :logger
        attr_accessor :started_request_log_level
      end

      # taggers: the log tags, as in `config.log_tags`: a Hash of named tags, or an Array of tags, whose
      # values are fixed, a Symbol that names a method of the request, or a Proc that is given the
      # request. Or a block that returns them, called once, as the middleware is built: the engine gives
      # it one that reads `config.log_tags` then, as Rails reads it for its own Rack logger.
      def initialize(app, taggers = nil)
        @app     = app
        @taggers = taggers || (yield if block_given?) || []
      end

      # Tags every entry logged while the request is served with the request's tags, from now until its
      # body is closed, as Rails' own Rack logger does, so that the entries logged while the server
      # iterates the body, such as those of a streamed template, have them too.
      def call(env)
        request = ::ActionDispatch::Request.new(env)
        pushed  = push_request_tags(request)
        call_app(request, env, pushed)
      end

      private

      @logger                    = SemanticLogger[::Rack]
      @started_request_log_level = :debug

      def call_app(request, env, pushed)
        instrumenter = ActiveSupport::Notifications.instrumenter
        handle       = instrumenter.build_handle "request.action_dispatch", request: request
        handle.start

        # No call site: no application code has run yet, and this middleware's caller is another one.
        logger.send(self.class.started_request_log_level, call_site: false) { started_request_message(request) }
        status, headers, body = @app.call(env)
        body                  = ::Rack::BodyProxy.new(body) { finish_request(handle, pushed) }
        [status, headers, body]
      rescue Exception
        finish_request(handle, pushed)
        raise
      end

      # Ends the request: finishes its instrumentation, and pops its tags, even when a subscriber of the
      # instrumentation raises.
      def finish_request(handle, pushed)
        handle&.finish
      ensure
        pop_request_tags(pushed)
      end

      # The method as the client sent it, as Rails' own Rack logger logs it: ActionDispatch::Request's
      # #request_method raises for a method that Rails does not know, such as the DEBUG or TRACK that
      # scanners send, and this middleware runs before ActionDispatch::ShowExceptions, which answers
      # that with a 405.
      def started_request_message(request)
        {
          message: "Started",
          payload: {
            method: request.get_header("REQUEST_METHOD"),
            path:   request.filtered_path,
            ip:     request.remote_ip
          }
        }
      end

      # Pushes the request's tags onto the current fiber, and returns how many to pop once the request
      # has ended (see #pop_request_tags): the named tags of a Hash of taggers, leaving out those whose
      # value is nil, or the tags of an Array, leaving out blank ones.
      def push_request_tags(request)
        return 0 if @taggers.empty?
        return logger.push_tags(*compute_tags(request)).size unless named_taggers?

        named_tags = compute_named_tags(request)
        return 0 if named_tags.empty?

        SemanticLogger.push_named_tags(named_tags)
        1
      end

      # Pops the tags that #push_request_tags pushed, once the server closes the body or the application
      # raises. Like Rails' own Rack logger, it expects the server to close the body in the thread, and
      # fiber, that called the middleware, whose tags they are.
      def pop_request_tags(count)
        return if count.zero?

        named_taggers? ? SemanticLogger.pop_named_tags(count) : logger.pop_tags(count)
      end

      def named_taggers?
        @taggers.is_a?(Hash)
      end

      def compute_tags(request)
        @taggers.collect do |tag|
          case tag
          when Proc
            tag.call(request)
          when Symbol
            request.send(tag)
          else
            tag
          end
        end
      end

      # Leave out any named tags with a nil value
      def compute_named_tags(request)
        tagged = {}
        @taggers.each_pair do |tag, value|
          resolved    =
            case value
            when Proc
              value.call(request)
            when Symbol
              request.send(value)
            else
              value
            end
          tagged[tag] = resolved unless resolved.nil?
        end
        tagged
      end

      def logger
        self.class.logger
      end
    end
  end
end
