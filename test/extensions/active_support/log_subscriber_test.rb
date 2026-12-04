require_relative "../../test_helper"

# The entries that a text log subscriber logs, Rails' own while `semantic` is false, or another gem's,
# record the application code behind them as their call site, not the subscriber's own frame.
class LogSubscriberCallSiteTest < ActiveSupport::TestCase
  # A log subscriber of another gem, which logs text through Active Support's level methods.
  # Compiled from a file of its own, so that its frames are not the application code.
  class GemLogSubscriber < ActiveSupport::LogSubscriber
    class_eval(<<~RUBY, "/gems/some_gem/lib/some_gem/log_subscriber.rb", 1) # rubocop:disable Style/EvalWithLocation
      def text(event)
        info("Text \#{event.payload[:value]}")
      end

      def block(event)
        debug { "Block \#{event.payload[:value]}" }
      end
    RUBY
  end

  # Records call sites at every level, with a cleaner that keeps only this file's frames, as the
  # application's code, unless another cleaner is given.
  def with_call_sites(cleaner = this_file_cleaner, &)
    call_site_level                = SemanticLogger.call_site_level
    SemanticLogger.call_site_level = :trace
    Rails.stub(:backtrace_cleaner, cleaner, &)
  ensure
    SemanticLogger.call_site_level = call_site_level
  end

  def this_file_cleaner
    ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
      cleaner.remove_silencers!
      cleaner.add_silencer { |line| !line.include?(__FILE__) }
    end
  end

  def no_app_cleaner
    ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
      cleaner.remove_silencers!
      cleaner.add_silencer { true }
    end
  end

  def subscriber(logger = SemanticLogger["Gem"])
    GemLogSubscriber.new.tap { |subscriber| subscriber.define_singleton_method(:logger) { logger } }
  end

  def event(value = 1)
    ActiveSupport::Notifications::Event.new("text.gem", nil, nil, 1, {value: value})
  end

  describe "a subscriber's level methods" do
    it "record the application code that caused the entry" do
      line     = nil
      messages = with_call_sites do
        semantic_logger_events do
          line = __LINE__ + 1
          subscriber.text(event)
        end
      end

      assert_equal 1, messages.count, messages
      assert_semantic_logger_event(messages[0], level: :info, name: "Gem", message: "Text 1")
      assert_equal [__FILE__, line], messages[0].call_site.file_name_and_line
    end

    it "record the application code for a message given in a block" do
      line     = nil
      messages = with_call_sites do
        semantic_logger_events do
          line = __LINE__ + 1
          subscriber.block(event(2))
        end
      end

      assert_semantic_logger_event(messages[0], level: :debug, message: "Block 2")
      assert_equal [__FILE__, line], messages[0].call_site.file_name_and_line
    end

    it "record no call site, rather than the subscriber's frame, without application code on the stack" do
      messages = with_call_sites(no_app_cleaner) do
        semantic_logger_events { subscriber.text(event) }
      end

      assert_semantic_logger_event(messages[0], message: "Text 1")
      assert_nil messages[0].call_site
    end

    it "do not look for the application code when call sites are off" do
      messages = Rails.stub(:backtrace_cleaner, -> { flunk("looked for the application code") }) do
        semantic_logger_events { subscriber.text(event) }
      end

      assert_semantic_logger_event(messages[0], message: "Text 1")
    end

    it "log through a logger that is not Semantic Logger's as Active Support does" do
      io = StringIO.new
      with_call_sites { subscriber(Logger.new(io)).text(event) }

      assert_includes io.string, "Text 1"
    end
  end

  describe "Rails::Rack::Logger" do
    it "records no call site for Started" do
      app      = Rails::Rack::Logger.new(->(_env) { [200, {}, []] })
      messages = with_call_sites do
        semantic_logger_events { app.call(Rack::MockRequest.env_for("/call_site"))[2].close }
      end
      started = messages.find { |log| log.message.to_s.start_with?("Started GET \"/call_site\"") }

      refute_nil started, messages
      assert_nil started.call_site
    end
  end

  describe "Active Record's query source" do
    it "records the application code that ran the query" do
      log_subscriber = ActiveRecord::LogSubscriber.new
      cleaner        = this_file_cleaner
      line           = nil
      messages       = with_call_sites do
        log_subscriber.stub(:backtrace_cleaner, cleaner) do
          semantic_logger_events do
            line = __LINE__ + 1
            log_subscriber.send(:log_query_source)
          end
        end
      end

      assert_semantic_logger_event(messages[0], level: :debug, message_includes: "↳ #{__FILE__}:#{line}:in ")
      assert_equal [__FILE__, line], messages[0].call_site.file_name_and_line
    end
  end

  describe "Active Job's enqueue source" do
    it "records the application code that enqueued the job" do
      log_subscriber = ActiveJob::LogSubscriber.new
      cleaner        = this_file_cleaner
      line           = nil
      messages       = with_call_sites do
        log_subscriber.stub(:backtrace_cleaner, cleaner) do
          semantic_logger_events do
            line = __LINE__ + 1
            log_subscriber.send(:log_enqueue_source)
          end
        end
      end

      assert_semantic_logger_event(messages[0], level: :info, message_includes: "↳ #{__FILE__}:#{line}:in ")
      assert_equal [__FILE__, line], messages[0].call_site.file_name_and_line
    end
  end

  describe "Action View's Rendering lines" do
    before do
      # Patched as Action View loads ActionView::Base, as an application does before it renders.
      ActionView::Base.name
      skip "Rails 8.2 logs them through the level methods" unless defined?(ActionView::LogSubscriber::Start)
    end

    it "records the application code that rendered the template" do
      start    = ActionView::LogSubscriber::Start.new
      payload  = {identifier: Rails.root.join("app/views/articles/new.html.erb").to_s, layout: "layouts/application"}
      line     = nil
      messages = with_call_sites do
        semantic_logger_events do
          line = __LINE__ + 1
          start.start("render_template.action_view", 1, payload)
        end
      end

      assert_semantic_logger_event(
        messages[0],
        level:   :debug,
        message: "  Rendering articles/new.html.erb within layouts/application"
      )
      assert_equal [__FILE__, line], messages[0].call_site.file_name_and_line
    end

    it "logs nothing for a partial" do
      messages = with_call_sites do
        semantic_logger_events do
          ActionView::LogSubscriber::Start.new.start("render_partial.action_view", 1, identifier: "x")
        end
      end

      assert_empty messages
    end
  end
end
