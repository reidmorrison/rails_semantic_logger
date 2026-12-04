require_relative "test_helper"

class ActionDispatchTest < ActionDispatch::IntegrationTest
  describe RailsSemanticLogger::ActionDispatch::LogSubscriber do
    let(:subscriber) { RailsSemanticLogger::ActionDispatch::LogSubscriber.new }

    def redirect_event(payload)
      ActiveSupport::Notifications::Event.new(
        "redirect.action_dispatch", 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload
      )
    end

    # Runs the block with the call site level at the level, then sets it back.
    def at_call_site_level(level)
      previous                       = SemanticLogger.call_site_level
      SemanticLogger.call_site_level = level
      yield
    ensure
      SemanticLogger.call_site_level = previous
    end

    it "replaces Rails' own subscriber" do
      classes = ActiveSupport::Notifications.notifier.all_listeners_for("redirect.action_dispatch").map do |listener|
        listener.instance_variable_get(:@delegate).class
      end

      assert_includes classes, RailsSemanticLogger::ActionDispatch::LogSubscriber
      refute_includes classes, ActionDispatch::LogSubscriber
    end

    describe "a redirect declared in the routes" do
      it "logs one entry with the location, the status and the duration" do
        messages = semantic_logger_events { get "/old_articles" }

        assert_response :found
        redirects = messages.select { |m| m.message == "Redirected to" }

        assert_equal 1, redirects.count, messages
        assert_semantic_logger_event(
          redirects.first,
          level:   :info,
          name:    "ActionController::Base",
          message: "Redirected to",
          payload: {location: "http://www.example.com/articles", status: 302, status_name: "Found"},
          metric:  :nil
        )
        assert_kind_of Float, redirects.first.duration
        refute(messages.any? { |m| m.message.to_s.start_with?("Completed") }, messages)
      end

      it "records where the routes declare it as its call site with verbose_redirect_logs" do
        skip "verbose_redirect_logs added in Rails 8.1" unless ActionDispatch.respond_to?(:verbose_redirect_logs)

        verbose = ActionDispatch.verbose_redirect_logs
        begin
          ActionDispatch.verbose_redirect_logs = true
          routes                               = ActionDispatch::Routing::RouteSet.new
          line                                 = __LINE__ + 1
          routes.draw { get "old", to: redirect("/new") }
          messages = at_call_site_level(:error) do
            semantic_logger_events { routes.call(Rack::MockRequest.env_for("http://www.example.com/old")) }
          end

          assert_equal 1, messages.count, messages
          assert_equal({location: "http://www.example.com/new", status: 301, status_name: "Moved Permanently"},
                       messages[0].payload)
          assert_equal __FILE__, messages[0].call_site.path
          assert_equal line, messages[0].call_site.line
        ensure
          ActionDispatch.verbose_redirect_logs = verbose
        end
      end
    end

    describe "#redirect" do
      it "names the status that Rails gives the redirect" do
        messages = semantic_logger_events do
          subscriber.redirect(redirect_event(location: "http://www.example.com/new", status: 301, request: nil))
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :info,
          message: "Redirected to",
          payload: {location: "http://www.example.com/new", status: 301, status_name: "Moved Permanently"}
        )
        assert_in_delta 5000, messages[0].duration, 100
      end

      # Rails 8.1+ captures where the routes declare the redirect only while verbose_redirect_logs is on,
      # as it draws them.
      it "records where the routes declare the redirect as its call site, at any level" do
        routes   = Rails.root.join("config/routes.rb").to_s
        messages = at_call_site_level(:error) do
          semantic_logger_events do
            subscriber.redirect(
              redirect_event(location: "/new", status: 301, request: nil,
                             source_location: "#{routes}:17:in 'block in <main>'")
            )
          end
        end

        assert_equal 1, messages.count, messages
        refute messages[0].payload.key?(:source_location), messages[0].payload
        assert_equal routes, messages[0].call_site.path
        assert_equal 17, messages[0].call_site.line
      end

      it "keeps in the payload a source location that is not a backtrace line" do
        messages = semantic_logger_events do
          subscriber.redirect(redirect_event(location: "/new", status: 301, request: nil, source_location: "routes"))
        end

        assert_equal "routes", messages[0].payload[:source_location]
      end

      it "records no call site without a source location, as no application code is on the stack" do
        messages = at_call_site_level(:trace) do
          semantic_logger_events do
            subscriber.redirect(redirect_event(location: "/new", status: 301, request: nil))
          end
        end

        assert_nil messages[0].call_site
      end

      it "logs nothing when the redirect raised, as it redirected nowhere" do
        error    = RuntimeError.new("boom")
        messages = semantic_logger_events do
          subscriber.redirect(redirect_event(request: nil, exception: [error.class.name, error.message],
                                             exception_object: error))
        end

        assert_empty messages
      end

      it "logs nothing while Action Controller's logger does not log :info" do
        messages = semantic_logger_events do
          ActionController::Base.logger.stub(:info?, false) do
            subscriber.redirect(redirect_event(location: "/new", status: 301, request: nil))
          end
        end

        assert_empty messages
      end
    end

    describe "#silenced?" do
      it "is silenced for redirects while Action Controller's logger does not log :info" do
        logger = ActionController::Base.logger

        assert(logger.with_level(:warn) { subscriber.silenced?("redirect.action_dispatch") })
        refute(logger.with_level(:info) { subscriber.silenced?("redirect.action_dispatch") })
      end
    end
  end
end
