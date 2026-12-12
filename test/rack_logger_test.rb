require_relative "test_helper"

class RackLoggerTest < Minitest::Test
  # A response body that logs an entry as the server iterates it, as a streamed template does, once the
  # middleware has returned.
  class LoggingBody
    attr_reader :tags_when_closed, :named_tags_when_closed

    def each
      SemanticLogger["RackLoggerTest"].info("Iterating the body")
      yield "chunk"
    end

    def close
      @tags_when_closed       = SemanticLogger.tags
      @named_tags_when_closed = SemanticLogger.named_tags
    end
  end

  describe RailsSemanticLogger::Rack::Logger do
    let(:body) { LoggingBody.new }
    let(:app) do
      lambda do |_env|
        SemanticLogger["RackLoggerTest"].info("Calling the application")
        [200, {}, body]
      end
    end

    # Serves the request as a server does: calls the middleware, then iterates the body, unless told not to,
    # and closes it. Returns the response.
    def serve(middleware, env = Rack::MockRequest.env_for("/stream"), iterate: true)
      response = middleware.call(env)
      response[2].each { |_chunk| nil } if iterate
      response[2].close
      response
    end

    def entry(events, message)
      events.find { |event| event.message == message }
    end

    describe "with named tags" do
      let(:middleware) { RailsSemanticLogger::Rack::Logger.new(app, {request_id: ->(_request) { "req-1" }}) }

      it "tags the entries logged while the body is iterated, and none once it is closed" do
        events = semantic_logger_events { serve(middleware) }

        assert_equal({request_id: "req-1"}, entry(events, "Calling the application").named_tags)
        assert_equal({request_id: "req-1"}, entry(events, "Iterating the body").named_tags)
        assert_empty SemanticLogger.named_tags
      end

      it "keeps the tags until the body is closed, then pops only its own" do
        SemanticLogger.named_tagged(outer: "yes") { serve(middleware) }

        assert_equal({outer: "yes", request_id: "req-1"}, body.named_tags_when_closed)
        assert_empty SemanticLogger.named_tags
      end

      it "pops the tags when the body is closed without being iterated" do
        SemanticLogger.named_tagged(outer: "yes") do
          serve(middleware, iterate: false)

          assert_equal({outer: "yes"}, SemanticLogger.named_tags)
        end
      end

      it "pops the tags when the application raises" do
        failing    = ->(_env) { raise ArgumentError, "boom" }
        middleware = RailsSemanticLogger::Rack::Logger.new(failing, {request_id: ->(_request) { "req-1" }})

        assert_raises(ArgumentError) { middleware.call(Rack::MockRequest.env_for("/")) }
        assert_empty SemanticLogger.named_tags
      end

      it "pops the tags when a subscriber to the request's instrumentation raises as the body is closed" do
        subscriber = ActiveSupport::Notifications.subscribe("request.action_dispatch") { raise ArgumentError, "boom" }
        response   = middleware.call(Rack::MockRequest.env_for("/stream"))

        assert_raises(ArgumentError) { response[2].close }
        assert_empty SemanticLogger.named_tags
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      it "pushes no tags when every value is nil" do
        middleware = RailsSemanticLogger::Rack::Logger.new(app, {request_id: ->(_request) {}})
        events     = semantic_logger_events { serve(middleware) }

        assert_empty entry(events, "Iterating the body").named_tags
        assert_empty SemanticLogger.named_tags
      end
    end

    describe "with tags" do
      let(:middleware) { RailsSemanticLogger::Rack::Logger.new(app, ["web", ->(_request) { "req-1" }, nil, ""]) }

      it "tags the entries logged while the body is iterated, leaving out blank tags, and none once it is closed" do
        events = semantic_logger_events { serve(middleware) }

        assert_equal %w[web req-1], entry(events, "Calling the application").tags
        assert_equal %w[web req-1], entry(events, "Iterating the body").tags
        assert_empty SemanticLogger.tags
      end

      it "keeps the tags until the body is closed, then pops only its own" do
        SemanticLogger.tagged("outer") { serve(middleware) }

        assert_equal %w[outer web req-1], body.tags_when_closed
        assert_empty SemanticLogger.tags
      end

      it "pops the tags when the application raises" do
        failing    = ->(_env) { raise ArgumentError, "boom" }
        middleware = RailsSemanticLogger::Rack::Logger.new(failing, ["web"])

        SemanticLogger.tagged("outer") do
          assert_raises(ArgumentError) { middleware.call(Rack::MockRequest.env_for("/")) }
          assert_equal %w[outer], SemanticLogger.tags
        end
      end
    end

    describe "Started" do
      # Scanners send methods such as DEBUG and TRACK, which Rails answers with a 405 from
      # ActionDispatch::ShowExceptions, inside this middleware.
      it "logs a method that Rails does not know, as the client sent it, and passes the request on" do
        env = Rack::MockRequest.env_for("/stream", :method => "TRACK", "REMOTE_ADDR" => "192.0.2.1")
        assert_raises(ActionController::UnknownHttpMethod) { ActionDispatch::Request.new(env).request_method }

        response = nil
        events   = semantic_logger_events { response = serve(RailsSemanticLogger::Rack::Logger.new(app), env) }

        assert_equal 200, response[0]
        assert_semantic_logger_event(
          entry(events, "Started"),
          name:    "Rack",
          level:   :debug,
          payload: {method: "TRACK", path: "/stream", ip: "192.0.2.1"}
        )
      end
    end

    describe "in the application's middleware stack" do
      let(:stack) { Rails.application.middleware }

      it "takes the place of Rails' own" do
        assert_includes stack, RailsSemanticLogger::Rack::Logger
        refute_includes stack, Rails::Rack::Logger
      end

      # Rails reads config.log_tags for its own Rack logger as it builds the middleware stack, once
      # config/initializers have run, where an application may set them.
      it "takes the log tags that config.log_tags has when the stack is built" do
        config          = Rails.application.config
        original        = config.log_tags
        config.log_tags = {tenant: ->(_request) { "acme" }}
        built           = stack.find { |middleware| middleware.klass == RailsSemanticLogger::Rack::Logger }.build(app)
        events          = semantic_logger_events { serve(built) }

        assert_equal({tenant: "acme"}, entry(events, "Iterating the body").named_tags)
      ensure
        config.log_tags = original
      end
    end
  end
end
