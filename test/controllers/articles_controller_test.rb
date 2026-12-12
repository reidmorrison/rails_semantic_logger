require_relative "../test_helper"

class ArticlesControllerTest < ActionDispatch::IntegrationTest
  # Dispatches another controller's action within its own, in the same thread, as an action that calls
  # a Rack application does.
  class OuterController < ActionController::Base
    def index
      InnerController.action(:index).call(request.env.dup)
      send_data "outer", filename: "outer.txt"
    end
  end

  class InnerController < ActionController::Base
    def index
      send_data "inner", filename: "inner.txt"
    end
  end

  class LiveController < ActionController::Base
    include ActionController::Live

    class << self
      # The thread that processed the last action.
      attr_accessor :thread
    end

    def index
      send_data "live", filename: "live.txt"
    end

    private

    # Processes the action in a thread of its own, as ActionController::Live does outside tests: Action
    # Controller's test case makes it process the action in the request's thread.
    def new_controller_thread(&)
      self.class.thread = Thread.new(&)
    end
  end

  describe ArticlesController do
    let(:params) { {article: {text: "Text1", title: "Title1"}} }

    # Active Record adds its query counts to the action's payload, so that a request records the
    # queries it sent to the database.
    it "records the queries the action sent to the database, without those the query cache served" do
      metrics = semantic_logger_metrics { get queried_articles_url }
      queries = metrics.find { |metric| metric.name == "rails.action_controller.process_action.queries" }

      assert queries, metrics.map(&:name)
      assert_equal 2, queries.value
      assert_equal({"code.function.name" => "ArticlesController#queried"}, queries.dimensions)
    end

    describe "#new" do
      it "shows new article" do
        get article_url(:new)

        assert_response :success
      end
    end

    describe "#create" do
      it "has no errors" do
        post articles_url(params: params)

        assert_response :success
      end

      it "successfully logs message" do
        messages = semantic_logger_events do
          post articles_url(params: params)
        end

        assert_equal 5, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          message: "Started",
          name:    "Rack",
          level:   :debug,
          payload: {
            method: "POST",
            path:   "/articles?article%5Btext%5D=Text1&article%5Btitle%5D=Title1",
            ip:     "127.0.0.1"
          }
        )

        assert_semantic_logger_event(
          messages[1],
          message: "Processing #create",
          name:    "ArticlesController",
          level:   :debug
        )

        assert_semantic_logger_event(
          messages[2],
          message: "Rendering",
          name:    "ActionView::Base",
          level:   :debug,
          payload: {
            identifier: "text template"
          }
        )

        assert_semantic_logger_event(
          messages[3],
          message: "Rendered",
          name:    "ActionView::Base",
          level:   :debug
        )

        assert_semantic_logger_event(
          messages[4],
          message:          "Completed #create",
          name:             "ArticlesController",
          level:            :info,
          payload_includes: {
            controller:     "ArticlesController",
            action:         "create",
            params:         {
              "article" => {
                "text"  => "Text1",
                "title" => "Title1"
              }
            },
            format:         "HTML",
            method:         "POST",
            path:           "/articles",
            status:         200,
            status_message: "OK"
          }
        )
      end

      it "customize action message" do
        old_action_message_format = RailsSemanticLogger::ActionController::LogSubscriber.action_message_format
        RailsSemanticLogger::ActionController::LogSubscriber.action_message_format = lambda { |message, payload|
          "#{message} #{payload[:controller]}##{payload[:action]}"
        }

        messages = semantic_logger_events do
          post articles_url(params: params)
        end

        assert_equal 5, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          message: "Started"
        )

        assert_semantic_logger_event(
          messages[1],
          message: "Processing ArticlesController#create"
        )

        assert_semantic_logger_event(
          messages[2],
          message: "Rendering"
        )

        assert_semantic_logger_event(
          messages[3],
          message: "Rendered"
        )

        assert_semantic_logger_event(
          messages[4],
          message: "Completed ArticlesController#create"
        )
      ensure
        RailsSemanticLogger::ActionController::LogSubscriber.action_message_format = old_action_message_format
      end
    end

    describe "structured payload" do
      it "includes gc_time, not allocations, on completed" do
        messages = semantic_logger_events do
          post articles_url(params: params)
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        refute completed.payload.key?(:allocations), completed.payload
        assert completed.payload.key?(:gc_time), completed.payload
      end

      it "omits params when there are none" do
        messages = semantic_logger_events do
          get article_url(:new)
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        refute completed.payload.key?(:params), completed.payload
      end

      it "strips the query string from the path" do
        messages = semantic_logger_events do
          get filtered_articles_url(title: "ok")
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        assert_equal "/articles/filtered", completed.payload[:path]
      end

      it "rounds *_runtime values to two decimals" do
        messages = semantic_logger_events do
          post articles_url(params: params)
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        assert_kind_of Float, completed.payload[:view_runtime]
        assert_equal completed.payload[:view_runtime].round(2), completed.payload[:view_runtime]
      end

      it "removes headers, request and response from the payload" do
        messages = semantic_logger_events do
          post articles_url(params: params)
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        refute completed.payload.key?(:headers), completed.payload
        refute completed.payload.key?(:request), completed.payload
        refute completed.payload.key?(:response), completed.payload
      end

      it "converts an uploaded file param to a string" do
        file = Rack::Test::UploadedFile.new(
          Rails.root.join("public", "favicon.ico").to_s, "image/x-icon"
        )

        messages = semantic_logger_events do
          post upload_articles_url, params: {file: file}
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        assert_kind_of String, completed.payload[:params]["file"]
      end

      it "converts a nested uploaded file param to a string" do
        file = Rack::Test::UploadedFile.new(
          Rails.root.join("public", "favicon.ico").to_s, "image/x-icon"
        )

        messages = semantic_logger_events do
          post upload_articles_url, params: {article: {title: "Title1", images: [file]}}
        end

        completed = messages.find { |m| m.message&.start_with?("Completed") }

        assert completed, messages
        article = completed.payload[:params]["article"]

        assert_equal "Title1", article["title"]
        assert_kind_of String, article["images"].first
        assert_includes article["images"].first, "ActionDispatch::Http::UploadedFile"
      end

      # Rails sets the status itself whenever the action raises, so only another instrumenter of the
      # event leaves it out.
      it "derives the status from the exception when status is nil" do
        subscriber = RailsSemanticLogger::ActionController::LogSubscriber.new
        event      = ActiveSupport::Notifications::Event.new(
          "process_action.action_controller", 5.seconds.ago, Time.zone.now, SecureRandom.uuid,
          {controller: "ArticlesController", action: "show", exception: ["ActiveRecord::RecordNotFound", "x"]}
        )

        messages = semantic_logger_events { subscriber.process_action(event) }

        assert_equal 1, messages.count, messages
        assert_equal 404, messages[0].payload[:status]
        assert_equal "Not Found", messages[0].payload[:status_message]
      end
    end

    describe "controller_logger fallback" do
      let(:subscriber) { RailsSemanticLogger::ActionController::LogSubscriber.new }

      def build_event(payload)
        ActiveSupport::Notifications::Event.new(
          "process_action.action_controller", Time.now, Time.now, "id", payload
        )
      end

      it "falls back to ActionController::Base.logger when no controller is present" do
        event = build_event(controller: nil)

        assert_equal ActionController::Base.logger, subscriber.send(:controller_logger, event)
      end

      it "falls back to ActionController::Base.logger when the controller cannot be resolved" do
        event = build_event(controller: "NoSuchController")

        assert_equal ActionController::Base.logger, subscriber.send(:controller_logger, event)
      end

      def event(name, payload = {})
        ActiveSupport::Notifications::Event.new("#{name}.action_controller", Time.now, Time.now, "id", payload)
      end

      it "logs an event that names no controller through the controller processing the action" do
        processing = {controller: "ArticlesController", action: "halted"}
        messages   = semantic_logger_events do
          subscriber.start_processing(event("start_processing", processing))
          subscriber.halted_callback(event("halted_callback", filter: :halt_chain))
          subscriber.process_action(event("process_action", processing))
          subscriber.halted_callback(event("halted_callback", filter: :halt_chain))
        end

        halted = messages.select { |m| m.message.start_with?("Filter chain halted") }

        assert_equal %w[ArticlesController ActionController::Base], halted.map(&:name), messages
      end

      it "logs an unpermitted parameters event through the controller that its context names" do
        context  = {controller: "ArticlesController", action: "filtered"}
        messages = semantic_logger_events do
          subscriber.unpermitted_parameters(event("unpermitted_parameters", keys: ["bogus"], context: context))
        end

        assert_equal ["ArticlesController"], messages.map(&:name), messages
      end

      def sent_data(messages, filename)
        messages.find { |m| m.message == "Sent data" && m.payload[:filename] == filename }
      end

      it "logs through the dispatching controller again once the action that it dispatched completes" do
        messages = semantic_logger_events { Rack::MockRequest.new(OuterController.action(:index)).get("/") }

        assert_equal "ArticlesControllerTest::InnerController", sent_data(messages, "inner.txt")&.name, messages
        assert_equal "ArticlesControllerTest::OuterController", sent_data(messages, "outer.txt")&.name, messages
      end

      it "logs an event in the thread of an ActionController::Live action through its controller" do
        messages = semantic_logger_events do
          Rack::MockRequest.new(LiveController.action(:index)).get("/")
          LiveController.thread.join
        end

        assert_equal "ArticlesControllerTest::LiveController", sent_data(messages, "live.txt")&.name, messages
      end

      # Here another subscriber of the Processing event raises, so that the action's Completed event
      # never comes.
      it "forgets the controller of an action that never completed once the request completes" do
        interrupt = ActiveSupport::Notifications.subscribe("start_processing.action_controller") { raise "interrupted" }
        begin
          assert_raises(RuntimeError) { get filtered_articles_url }
        ensure
          ActiveSupport::Notifications.unsubscribe(interrupt)
        end

        messages = semantic_logger_events do
          ActiveSupport::Notifications.instrument("halted_callback.action_controller", filter: :halt_chain)
        end

        assert_equal ["ActionController::Base"], messages.map(&:name), messages
      end
    end

    describe "#halted" do
      it "logs the halted filter chain" do
        messages = semantic_logger_events do
          get halted_articles_url
        end

        halted = messages.find { |m| m.message&.start_with?("Filter chain halted") }

        assert halted, messages
        assert_equal :info, halted.level
        assert_equal "Filter chain halted as a callback rendered or redirected", halted.message
        assert_equal "halt_chain", halted.payload[:filter]
      end

      # The event names no controller, so it is logged through the logger of the controller that
      # processes the action, as the request's other entries are.
      it "logs through the controller's logger" do
        messages = semantic_logger_events do
          get halted_articles_url
        end

        halted = messages.find { |m| m.message&.start_with?("Filter chain halted") }

        assert halted, messages
        assert_equal "ArticlesController", halted.name
      end
    end

    describe "#download_data" do
      it "logs sent data with the file name" do
        messages = semantic_logger_events do
          get download_data_articles_url
        end

        sent = messages.find { |m| m.message == "Sent data" }

        assert sent, messages
        assert_equal "greeting.txt", sent.payload[:filename]
        assert_equal "ArticlesController", sent.name
      end
    end

    describe "#download_file" do
      it "logs sent file with the path" do
        messages = semantic_logger_events do
          get download_file_articles_url
        end

        sent = messages.find { |m| m.message == "Sent file" }

        assert sent, messages
        assert sent.payload[:path].to_s.end_with?("favicon.ico"), sent.payload
        assert_equal "ArticlesController", sent.name
      end
    end

    describe "#redirector" do
      it "logs the redirect location" do
        messages = semantic_logger_events do
          get redirector_articles_url
        end

        redirect = messages.find { |m| m.message == "Redirected to" }

        assert redirect, messages
        assert_equal article_url(:new), redirect.payload[:location]
      end

      # Call sites are off at :info, as they are outside development, so that only
      # verbose_redirect_logs records it.
      it "records the redirect's call site when verbose_redirect_logs is enabled" do
        skip "verbose_redirect_logs added in Rails 8.1" unless ActionDispatch.respond_to?(:verbose_redirect_logs)

        old             = ActionDispatch.verbose_redirect_logs
        call_site_level = SemanticLogger.call_site_level
        subscriber      = RailsSemanticLogger::ActionController::LogSubscriber
        cleaner         = subscriber.backtrace_cleaner
        begin
          ActionDispatch.verbose_redirect_logs = true
          SemanticLogger.call_site_level       = :error
          # The application's cleaner has no silencers in these tests (see test_helper.rb).
          subscriber.backtrace_cleaner = Rails::BacktraceCleaner.new
          messages                     = semantic_logger_events do
            get redirector_articles_url
          end

          redirect = messages.find { |m| m.message == "Redirected to" }

          assert redirect, messages
          refute redirect.payload.key?(:source), redirect.payload
          assert redirect.call_site, redirect.inspect
          # Rails does not clean backtraces when BACKTRACE is set.
          unless ENV["BACKTRACE"]
            assert_equal Rails.root.join("app/controllers/articles_controller.rb").to_s, redirect.call_site.path
            assert_match(/redirector\z/, redirect.call_site.label)
          end
        ensure
          ActionDispatch.verbose_redirect_logs = old
          SemanticLogger.call_site_level       = call_site_level
          subscriber.backtrace_cleaner         = cleaner
        end
      end
    end

    describe "#open_redirector" do
      it "logs an open redirect at :warn when action_on_open_redirect is :notify" do
        skip "open_redirect.action_controller instrumented in Rails 8.1" if Rails.version.to_f < 8.1

        original_action = ActionController::Base.action_on_open_redirect
        original_raise  = ActionController::Base.raise_on_open_redirects
        begin
          ActionController::Base.action_on_open_redirect = :notify
          ActionController::Base.raise_on_open_redirects = false
          # Also capture a backtrace for every entry at :warn, which must not replace the redirect's.
          messages = with_backtrace_level(:warn) do
            semantic_logger_events { get open_redirector_articles_url }
          end

          open_redirect = messages.find { |m| m.message == "Open redirect detected" }

          assert open_redirect, messages
          assert_semantic_logger_event(
            open_redirect,
            level:   :warn,
            name:    "ArticlesController",
            payload: {
              location:       "https://elsewhere.example.com/landing",
              request_method: "GET",
              request_path:   "/articles/open_redirector"
            },
            metric:  :nil
          )
          # The stack trace of the redirect starts where Rails redirects, not in this gem's subscriber.
          # Rails' own frames are kept as test_helper removes Rails.backtrace_cleaner's silencers.
          assert_includes open_redirect.backtrace.to_a.first, "action_controller/metal/redirecting.rb",
                          "expected the redirect's stack trace as the backtrace"
        ensure
          ActionController::Base.action_on_open_redirect = original_action
          ActionController::Base.raise_on_open_redirects = original_raise
        end
      end
    end

    describe "#path_relative_redirector" do
      it "logs a path relative redirect at :warn when action_on_path_relative_redirect is :notify" do
        skip "unsafe_redirect.action_controller instrumented in Rails 8.1" if Rails.version.to_f < 8.1

        original_action = ActionController::Base.action_on_path_relative_redirect
        begin
          ActionController::Base.action_on_path_relative_redirect = :notify
          messages = semantic_logger_events do
            get path_relative_redirector_articles_url
          end

          unsafe_redirect = messages.find { |m| m.message&.start_with?("Path relative URL redirect") }

          assert unsafe_redirect, messages
          assert_semantic_logger_event(
            unsafe_redirect,
            level:   :warn,
            message: "Path relative URL redirect detected",
            name:    "ArticlesController",
            payload: {url: "landing"}
          )
          refute_empty unsafe_redirect.backtrace.to_a, "expected the redirect's stack trace as the backtrace"
        ensure
          ActionController::Base.action_on_path_relative_redirect = original_action
        end
      end
    end

    describe "#rescued" do
      it "logs the rescue_from handler" do
        skip "rescue_from_callback instrumented in Rails 8.1" if Rails.version.to_f < 8.1

        messages = semantic_logger_events do
          get rescued_articles_url
        end

        rescued = messages.find { |m| m.message == "rescue_from handled exception" }

        assert rescued, messages
        assert_equal "ArticlesController", rescued.name
        assert_equal "ArticlesController::Handled", rescued.payload[:exception_class]
        assert_equal "boom", rescued.payload[:exception_message]
        assert_kind_of String, rescued.payload[:exception_backtrace]
        assert_nil rescued.exception
      end
    end

    describe "#filtered" do
      it "logs unpermitted parameters with keys and context" do
        old = ActionController::Parameters.action_on_unpermitted_parameters
        begin
          ActionController::Parameters.action_on_unpermitted_parameters = :log
          messages = semantic_logger_events do
            get filtered_articles_url(title: "ok", bogus: "nope")
          end

          unpermitted = messages.find { |m| m.message&.start_with?("Unpermitted parameter") }

          assert unpermitted, messages
          assert_equal "ArticlesController", unpermitted.name
          assert_equal :debug, unpermitted.level
          assert_equal "Unpermitted parameters", unpermitted.message
          assert_equal ["bogus"], unpermitted.payload[:unpermitted_keys]
          assert_equal "ArticlesController", unpermitted.payload[:context][:controller]
          assert_equal "filtered", unpermitted.payload[:context][:action]
          # The request refers back to itself, so a JSON formatter overflows the stack on it.
          refute unpermitted.payload[:context].key?(:request), unpermitted.payload
        ensure
          ActionController::Parameters.action_on_unpermitted_parameters = old
        end
      end
    end

    describe "CSRF failure" do
      # Rails 8.2+ instruments the failure and this gem logs it; earlier Rails calls logger.warn
      # directly. A cross-site Sec-Fetch-Site header fails verification on every version.
      # Rails 8.2 raises InvalidCrossOriginRequest and deprecates the InvalidAuthenticityToken
      # that earlier versions raise, so expect their common superclass.
      it "logs one warning" do
        original = ActionController::Base.allow_forgery_protection
        ActionController::Base.allow_forgery_protection = true

        messages = semantic_logger_events do
          assert_raises(ActionController::ActionControllerError) do
            post articles_url(params: params), headers: {"Sec-Fetch-Site" => "cross-site"}
          end
        end

        warnings = messages.select { |m| m.level == :warn }

        assert_equal 1, warnings.count, messages
        assert_semantic_logger_event(warnings[0], name: "ArticlesController")
        assert_match(/CSRF|cross-site/, warnings[0].message)
      ensure
        ActionController::Base.allow_forgery_protection = original
      end
    end

    describe "#show" do
      it "raises and logs exception" do
        # we're testing ActionDispatch::DebugExceptions in fact
        messages = semantic_logger_events do
          old_show = Rails.application.env_config["action_dispatch.show_exceptions"]
          begin
            Rails.application.env_config["action_dispatch.show_exceptions"] = :all
            get article_url(:show)
          rescue ActiveRecord::RecordNotFound
            # expected
          ensure
            Rails.application.env_config["action_dispatch.show_exceptions"] = old_show
          end
        end

        assert_equal 4, messages.count, messages
        assert_kind_of ActiveRecord::RecordNotFound, messages[3].exception
      end

      it "raises and does not log exception when action_dispatch.log_rescued_responses is false" do
        skip "Not applicable to older rails" if Rails.version.to_f < 7.1
        # we're testing ActionDispatch::DebugExceptions here too
        messages = semantic_logger_events do
          old_show = Rails.application.env_config["action_dispatch.show_exceptions"]
          old_log_rescued_responses = Rails.application.env_config["action_dispatch.log_rescued_responses"]

          begin
            Rails.application.env_config["action_dispatch.show_exceptions"] = :all
            Rails.application.env_config["action_dispatch.log_rescued_responses"] = false
            get article_url(:show)
          rescue ActiveRecord::RecordNotFound
            # expected
          ensure
            Rails.application.env_config["action_dispatch.show_exceptions"] = old_show
            Rails.application.env_config["action_dispatch.log_rescued_responses"] = old_log_rescued_responses
          end
        end

        assert_equal 3, messages.count, messages
      end
    end
  end
end
