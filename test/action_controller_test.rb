require_relative "test_helper"

class ActionControllerTest < Minitest::Test
  describe "RailsSemanticLogger::ActionController::LogSubscriber" do
    let(:subscriber) { RailsSemanticLogger::ActionController::LogSubscriber.new }

    describe "#process_action" do
      it "does not fail if params is not a Hash nor an instance of ActionController::Parameters" do
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            params: "{}"
          }
        )

        messages = semantic_logger_events do
          subscriber.process_action(event)
        end

        assert_equal 1, messages.count, messages
        assert_equal "{}", messages[0].payload[:params]
      end

      it "logs ActionController::Parameters as a Hash, without the internal parameters" do
        params = ActionController::Parameters.new(
          "controller" => "articles", "action" => "create", "article" => {"title" => "Title1"}
        )
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {controller: "ArticlesController", action: "create", params: params}
        )

        messages = semantic_logger_events do
          subscriber.process_action(event)
        end

        assert_equal 1, messages.count, messages
        logged = messages[0].payload[:params]

        assert_kind_of Hash, logged
        assert_equal({"article" => {"title" => "Title1"}}, logged.to_h)
      end

      it "leaves out params with only internal parameters" do
        params = ActionController::Parameters.new("controller" => "articles", "action" => "index")
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {controller: "ArticlesController", action: "index", params: params}
        )

        messages = semantic_logger_events do
          subscriber.process_action(event)
        end

        refute messages[0].payload.key?(:params), messages[0].payload
      end

      it "includes cpu_time and idle_time in the payload" do
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            controller: "ArticlesController",
            action:     "index",
            status:     200
          }
        )

        messages = semantic_logger_events do
          subscriber.process_action(event)
        end

        assert_equal 1, messages.count, messages
        payload = messages[0].payload

        assert_instance_of Float, payload[:cpu_time]
        assert_instance_of Float, payload[:idle_time]
      end

      it "carries no metric: the controller metrics record it" do
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            controller: "ArticlesController",
            action:     "index",
            status:     200
          }
        )

        messages = semantic_logger_events do
          subscriber.process_action(event)
        end

        assert_equal 1, messages.count, messages
        assert_nil messages[0].metric
      end
    end

    # The exception is logged on its own entry by ActionDispatch::DebugExceptions, and Rails' own
    # Completed line does not name it either.
    describe "#process_action of an action that raised" do
      it "does not log the exception in its payload" do
        error = ActiveRecord::RecordNotFound.new("Couldn't find Article")
        event = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            controller:       "ArticlesController",
            action:           "show",
            exception:        [error.class.name, error.message],
            exception_object: error
          }
        )

        messages = semantic_logger_events { subscriber.process_action(event) }

        assert_equal 1, messages.count, messages
        refute_includes messages[0].payload, :exception_object
        refute_includes messages[0].payload, :exception
        assert_equal 404, messages[0].payload[:status]
      end
    end

    describe "fragment cache events" do
      before do
        @fragment_cache_logging = ActionController::Base.enable_fragment_cache_logging
        ActionController::Base.enable_fragment_cache_logging = true
      end

      after { ActionController::Base.enable_fragment_cache_logging = @fragment_cache_logging }

      def cache_event(name, payload)
        ActiveSupport::Notifications::Event.new(
          "#{name}.action_controller", 5.seconds.ago, Time.zone.now, SecureRandom.uuid,
          {controller: "articles", action: "index"}.merge(payload)
        )
      end

      # expand_cache_key prefixes ENV["RAILS_CACHE_ID"], or else ENV["RAILS_APP_VERSION"].
      def with_cache_id(cache_id)
        saved = %w[RAILS_CACHE_ID RAILS_APP_VERSION].to_h { |name| [name, ENV.fetch(name, nil)] }
        ENV["RAILS_CACHE_ID"]    = cache_id
        ENV["RAILS_APP_VERSION"] = nil
        yield
      ensure
        saved.each { |name, value| ENV[name] = value }
      end

      it "logs the key expanded, as Rails' log does" do
        event    = cache_event("read_fragment", key: [:views, "articles/index:5f66", "list"])
        messages = with_cache_id(nil) { semantic_logger_events { subscriber.read_fragment(event) } }

        assert_equal 1, messages.count, messages
        assert_equal "Read fragment", messages[0].message
        assert_equal({key: "views/articles/index:5f66/list"}, messages[0].payload)
      end

      it "logs the key with the cache id that Rails prefixes" do
        event    = cache_event("read_fragment", key: [:views, "articles/index:5f66", "list"])
        messages = with_cache_id("abc") { semantic_logger_events { subscriber.read_fragment(event) } }

        assert_equal "Read fragment", messages[0].message
        assert_equal "abc/views/articles/index:5f66/list", messages[0].payload[:key]
      end

      # expand_cache_key would prefix ENV["RAILS_APP_VERSION"] to a page's path.
      it "logs the path of a cached page as it is" do
        app_version = ENV.fetch("RAILS_APP_VERSION", nil)
        ENV["RAILS_APP_VERSION"] = "1.2.3"
        path     = "/var/app/public/articles.html"
        messages = semantic_logger_events { subscriber.write_page(cache_event("write_page", path: path)) }

        assert_equal 1, messages.count, messages
        assert_equal "Write page", messages[0].message
        assert_equal({path: path}, messages[0].payload)
      ensure
        ENV["RAILS_APP_VERSION"] = app_version
      end
    end

    describe "#redirect_to" do
      it "logs the redirect without a metric" do
        event = ActiveSupport::Notifications::Event.new(
          "redirect_to.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://example.com/", request: nil}
        )

        messages = semantic_logger_events do
          subscriber.redirect_to(event)
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :info,
          message: "Redirected to",
          metric:  :nil
        )
      end

      it "does not look for the call site with verbose_redirect_logs while the logger does not log :info" do
        skip "verbose_redirect_logs added in Rails 8.1" unless ActionDispatch.respond_to?(:verbose_redirect_logs)

        verbose = ActionDispatch.verbose_redirect_logs
        cleaner = RailsSemanticLogger::ActionController::LogSubscriber.backtrace_cleaner
        frames  = 0
        begin
          ActionDispatch.verbose_redirect_logs = true
          RailsSemanticLogger::ActionController::LogSubscriber.backtrace_cleaner =
            ActiveSupport::BacktraceCleaner.new.tap do |c|
              c.add_silencer do
                frames += 1
                false
              end
            end
          event = ActiveSupport::Notifications::Event.new(
            "redirect_to.action_controller", 5.seconds.ago, Time.zone.now, SecureRandom.uuid,
            {location: "https://example.com/", request: nil}
          )

          ActionController::Base.logger.stub(:info?, false) { subscriber.redirect_to(event) }

          assert_equal 0, frames

          # It does while the logger logs :info.
          semantic_logger_events { subscriber.redirect_to(event) }

          assert_operator frames, :>, 0
        ensure
          ActionDispatch.verbose_redirect_logs                                   = verbose
          RailsSemanticLogger::ActionController::LogSubscriber.backtrace_cleaner = cleaner
        end
      end
    end

    describe ".backtrace_cleaner" do
      it "is the application's backtrace cleaner" do
        assert_same Rails.backtrace_cleaner, RailsSemanticLogger::ActionController::LogSubscriber.backtrace_cleaner
      end
    end

    # Rails 8.1+ instruments this event; earlier versions never do, so call the handler directly.
    describe "#open_redirect" do
      # The application's cleaner has no silencers in these tests (see test_helper.rb), and none at all
      # when BACKTRACE is set, so these tests use a cleaner of their own.
      before { subscriber.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new }

      it "logs application frames relative to Rails.root with the application's cleaner" do
        skip "Rails does not clean backtraces when BACKTRACE is set" if ENV["BACKTRACE"]

        subscriber.backtrace_cleaner = Rails::BacktraceCleaner.new
        event                        = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            location:    "https://elsewhere.example.com/",
            request:     nil,
            stack_trace: [
              "#{Gem.path.first}/gems/actionpack-8.1.4/lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'",
              "#{Rails.root}/app/controllers/articles_controller.rb:26:in 'open_redirector'"
            ]
          }
        )

        messages = semantic_logger_events do
          subscriber.open_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_equal ["app/controllers/articles_controller.rb:26:in 'open_redirector'"], messages[0].backtrace
      end

      it "logs the location and request at :warn with the redirect's stack trace" do
        request = ActionDispatch::TestRequest.create("REQUEST_METHOD" => "POST", "PATH_INFO" => "/articles")
        event   = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: request, stack_trace: ["app/x.rb:1"]}
        )

        messages = semantic_logger_events do
          subscriber.open_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :warn,
          message: "Open redirect detected",
          payload: {location: "https://elsewhere.example.com/", request_method: "POST", request_path: "/articles"},
          metric:  :nil
        )
        assert_equal ["app/x.rb:1"], messages[0].backtrace
      end

      # semantic_logger 5.2+ keeps a backtrace captured at the deprecated backtrace_level over one
      # returned from a logging block, so the redirect's stack trace goes with the log call.
      it "keeps the redirect's stack trace when the deprecated backtrace_level also captures one" do
        event = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: nil, stack_trace: ["app/x.rb:1"]}
        )

        messages = with_backtrace_level(:warn) do
          semantic_logger_events { subscriber.open_redirect(event) }
        end

        assert_equal 1, messages.count, messages
        assert_equal ["app/x.rb:1"], messages[0].backtrace
        refute messages[0].payload.key?(:backtrace), messages[0].payload
      end

      it "leaves request details out when the event has no request" do
        event = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: nil, stack_trace: nil}
        )

        messages = semantic_logger_events do
          subscriber.open_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_equal({location: "https://elsewhere.example.com/"}, messages[0].payload)
      end

      it "logs under the logger of the controller handling the request" do
        request                     = ActionDispatch::TestRequest.create
        request.controller_instance = ArticlesController.new
        event                       = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: request, stack_trace: nil}
        )

        messages = semantic_logger_events do
          subscriber.open_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_equal "ArticlesController", messages[0].name
      end

      it "removes gem frames from the backtrace" do
        gem_frame = "#{Gem.path.first}/gems/actionpack-8.1.4/lib/action_controller/metal/redirecting.rb:293"
        event     = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: nil, stack_trace: [gem_frame, "app/x.rb:1"]}
        )

        messages = semantic_logger_events do
          subscriber.open_redirect(event)
        end

        assert_equal ["app/x.rb:1"], messages[0].backtrace
      end

      describe "when every frame is in a gem, as for a redirect from an engine's controller" do
        let(:gems) { "#{Gem.path.first}/gems" }
        let(:action_file) { "#{gems}/devise-4.9.4/app/controllers/devise/sessions_controller.rb" }
        let(:rails_frame) { "#{gems}/actionpack-8.1.4/lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'" }
        let(:rack_frame) { "#{gems}/rack-3.2.0/lib/rack/head.rb:15:in 'call'" }

        # A request handled by an engine's controller, whose `create` action is defined in a gem's
        # file, as Devise's actions are, so that Ruby reports that file as the action's source.
        def engine_request(action_name)
          engine = Class.new(ActionController::Base)
          engine.class_eval("def create; end", action_file, 18) # rubocop:disable Style/EvalWithLocation
          controller                  = engine.new
          controller.action_name      = action_name
          request                     = ActionDispatch::TestRequest.create
          request.controller_instance = controller
          request
        end

        def logged_backtrace(request, stack_trace)
          event = ActiveSupport::Notifications::Event.new(
            "open_redirect.action_controller",
            5.seconds.ago,
            Time.zone.now,
            SecureRandom.uuid,
            {location: "https://elsewhere.example.com/", request: request, stack_trace: stack_trace}
          )
          messages = semantic_logger_events do
            subscriber.open_redirect(event)
          end

          assert_equal 1, messages.count, messages
          messages[0].backtrace
        end

        # Here through the responders gem and past an APM hook inside redirect_to.
        it "starts at the frame in the controller action's file" do
          stack_trace = [
            rails_frame,
            "#{gems}/appsignal-4.5.0/lib/appsignal/hooks/active_support_notifications.rb:20:in 'instrument'",
            "#{gems}/responders-3.1.1/lib/action_controller/responder.rb:204:in 'navigation_behavior'",
            "#{action_file}:23:in 'create'",
            rack_frame
          ]

          assert_equal [
            "devise (4.9.4) app/controllers/devise/sessions_controller.rb:23:in 'create'",
            "rack (3.2.0) lib/rack/head.rb:15:in 'call'"
          ], logged_backtrace(engine_request("create"), stack_trace)
        end

        it "starts at the action's own frame when a prepended module wraps it" do
          wrapper_file = "#{gems}/apm-1.0.0/lib/apm/action_wrapper.rb"
          wrapper      = Module.new
          wrapper.module_eval("def create; super; end", wrapper_file, 3) # rubocop:disable Style/EvalWithLocation
          request = engine_request("create")
          request.controller_instance.class.prepend(wrapper)
          stack_trace = [rails_frame, "#{action_file}:23:in 'create'", "#{wrapper_file}:3:in 'create'", rack_frame]

          assert_equal [
            "devise (4.9.4) app/controllers/devise/sessions_controller.rb:23:in 'create'",
            "apm (1.0.0) lib/apm/action_wrapper.rb:3:in 'create'",
            "rack (3.2.0) lib/rack/head.rb:15:in 'call'"
          ], logged_backtrace(request, stack_trace)
        end

        # As for a redirect from a before_action, which runs before the action does.
        it "keeps every frame when none is in the action's file" do
          assert_equal [
            "actionpack (8.1.4) lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'",
            "rack (3.2.0) lib/rack/head.rb:15:in 'call'"
          ], logged_backtrace(engine_request("create"), [rails_frame, rack_frame])
        end

        # As for an action that only renders a template.
        it "keeps every frame when the action is not a method" do
          assert_equal [
            "actionpack (8.1.4) lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'",
            "rack (3.2.0) lib/rack/head.rb:15:in 'call'"
          ], logged_backtrace(engine_request("show"), [rails_frame, rack_frame])
        end
      end

      it "does not fail when ActionController::Base has no logger" do
        event = ActiveSupport::Notifications::Event.new(
          "open_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {location: "https://elsewhere.example.com/", request: nil, stack_trace: nil}
        )

        ActionController::Base.stub(:logger, nil) do
          assert_nil subscriber.open_redirect(event)
        end
      end
    end

    # Rails 8.1+ instruments this event; earlier versions never do, so call the handler directly.
    describe "#unsafe_redirect" do
      # As for #open_redirect.
      before { subscriber.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new }

      it "logs the message and url at :warn with the redirect's stack trace" do
        event = ActiveSupport::Notifications::Event.new(
          "unsafe_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {url: "foo", message: 'Path relative URL redirect detected: "foo"', stack_trace: ["app/x.rb:1"]}
        )

        messages = semantic_logger_events do
          subscriber.unsafe_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :warn,
          message: "Path relative URL redirect detected",
          payload: {url: "foo"},
          metric:  :nil
        )
        assert_equal ["app/x.rb:1"], messages[0].backtrace
      end

      # Its event names no controller, so there is no action file to start from.
      it "keeps every frame, with gem paths shortened, when every frame is in a gem" do
        gems  = "#{Gem.path.first}/gems"
        event = ActiveSupport::Notifications::Event.new(
          "unsafe_redirect.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            url:         "foo",
            message:     'Path relative URL redirect detected: "foo"',
            stack_trace: [
              "#{gems}/actionpack-8.1.4/lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'",
              "#{gems}/rack-3.2.0/lib/rack/head.rb:15:in 'call'"
            ]
          }
        )

        messages = semantic_logger_events do
          subscriber.unsafe_redirect(event)
        end

        assert_equal 1, messages.count, messages
        assert_equal [
          "actionpack (8.1.4) lib/action_controller/metal/redirecting.rb:161:in 'redirect_to'",
          "rack (3.2.0) lib/rack/head.rb:15:in 'call'"
        ], messages[0].backtrace
      end
    end

    describe "#start_processing" do
      let(:event) do
        ActiveSupport::Notifications::Event.new(
          "start_processing.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            controller: "ArticlesController",
            action:     "index"
          }
        )
      end

      after do
        # Restore the default so the option does not leak into other tests.
        RailsSemanticLogger::ActionController::LogSubscriber.processing_log_level = :debug
        # Forget the controller that start_processing remembers, as no process_action follows it here.
        ActiveSupport::IsolatedExecutionState.delete(RailsSemanticLogger::ActionController::LogSubscriber::CONTROLLER_KEY)
      end

      it "logs the Processing message at :debug by default" do
        RailsSemanticLogger::ActionController::LogSubscriber.processing_log_level = :debug

        messages = semantic_logger_events do
          subscriber.start_processing(event)
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :debug,
          message: "Processing #index"
        )
      end

      it "logs the Processing message at :info when processing_log_level is :info" do
        RailsSemanticLogger::ActionController::LogSubscriber.processing_log_level = :info

        messages = semantic_logger_events do
          subscriber.start_processing(event)
        end

        assert_equal 1, messages.count, messages
        assert_semantic_logger_event(
          messages[0],
          level:   :info,
          message: "Processing #index"
        )
      end
    end

    # Rails 8.2+ instruments these events; earlier versions never do, so call the handlers directly.
    describe "CSRF events" do
      def csrf_event(name, sec_fetch_site: "cross-site", message: nil)
        ActiveSupport::Notifications::Event.new(
          "#{name}.action_controller",
          5.seconds.ago,
          Time.zone.now,
          SecureRandom.uuid,
          {
            request:        nil,
            controller:     "ArticlesController",
            action:         "create",
            sec_fetch_site: sec_fetch_site,
            message:        message
          }
        )
      end

      describe "#csrf_request_blocked" do
        it "logs a fixed message at :warn, with Rails' message in the payload" do
          event = csrf_event(:csrf_request_blocked, message: "Can't verify CSRF token authenticity.")

          messages = semantic_logger_events do
            subscriber.csrf_request_blocked(event)
          end

          assert_equal 1, messages.count, messages
          assert_semantic_logger_event(
            messages[0],
            level:   :warn,
            name:    "ArticlesController",
            message: "CSRF request blocked",
            payload: {controller: "ArticlesController", action: "create", sec_fetch_site: "cross-site",
                      message: "Can't verify CSRF token authenticity."},
            metric:  :nil
          )
        end
      end

      describe "#csrf_javascript_blocked" do
        it "logs a fixed message at :warn, with Rails' message in the payload" do
          event = csrf_event(:csrf_javascript_blocked, message: "Security warning: an embedded <script> tag")

          messages = semantic_logger_events do
            subscriber.csrf_javascript_blocked(event)
          end

          assert_equal 1, messages.count, messages
          assert_semantic_logger_event(
            messages[0],
            level:   :warn,
            name:    "ArticlesController",
            message: "Cross-origin JavaScript request blocked",
            payload: {controller: "ArticlesController", action: "create", sec_fetch_site: "cross-site",
                      message: "Security warning: an embedded <script> tag"},
            metric:  :nil
          )
        end
      end

      describe "#csrf_token_fallback" do
        it "logs at :warn and leaves a missing Sec-Fetch-Site out of the payload" do
          event = csrf_event(:csrf_token_fallback, sec_fetch_site: nil)

          messages = semantic_logger_events do
            subscriber.csrf_token_fallback(event)
          end

          assert_equal 1, messages.count, messages
          assert_semantic_logger_event(
            messages[0],
            level:   :warn,
            name:    "ArticlesController",
            message: "Falling back to CSRF token verification",
            payload: {controller: "ArticlesController", action: "create"},
            metric:  :nil
          )
        end
      end

      it "logs nothing when log_warning_on_csrf_failure is off" do
        original = ActionController::Base.log_warning_on_csrf_failure
        ActionController::Base.log_warning_on_csrf_failure = false

        messages = semantic_logger_events do
          subscriber.csrf_request_blocked(csrf_event(:csrf_request_blocked, message: "blocked"))
          subscriber.csrf_javascript_blocked(csrf_event(:csrf_javascript_blocked, message: "blocked"))
          subscriber.csrf_token_fallback(csrf_event(:csrf_token_fallback))
        end

        assert_empty messages
      ensure
        ActionController::Base.log_warning_on_csrf_failure = original
      end
    end
  end
end
