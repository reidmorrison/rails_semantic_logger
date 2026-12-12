require_relative "../../test_helper"
require "action_view/testing/resolvers"

# An exception raised while a template streams is logged as a fatal entry with the exception, and from
# Rails 8.2, whose own method reports it to the error reporter instead of logging it, reported too.
class StreamingTemplateRendererTest < ActiveSupport::TestCase
  class StreamingController < ActionController::Base
    self.view_paths = ActionView::FixtureResolver.new(
      "layouts/streaming.html.erb"                                => "<html><%= yield %></html>",
      "streaming_template_renderer_test/streaming/index.html.erb" => "Streamed <%= raise 'boom' %>"
    )
    layout "streaming"

    def index
      render stream: true
    end
  end

  # Streams the response's body, as an app server does, and returns the entries logged meanwhile.
  def stream
    semantic_logger_events { Rack::MockRequest.new(StreamingController.action(:index)).get("/") }
  end

  def fatal_entry(messages)
    fatal = messages.select { |message| message.level == :fatal }

    assert_equal 1, fatal.count, messages
    fatal.first
  end

  describe "ActionView::StreamingTemplateRenderer::Body#log_error" do
    it "logs the exception as one fatal entry" do
      entry = fatal_entry(stream)

      assert_equal "ActionView::Base", entry.name
      assert_kind_of ActionView::Template::Error, entry.exception
      assert_equal "boom", entry.exception.message
    end

    it "reports the exception to the error reporter, as Rails does from Rails 8.2 only" do
      if ActionView.gem_version >= Gem::Version.new("8.2.0.alpha")
        messages = nil
        report   = assert_error_reported(ActionView::Template::Error) { messages = stream }

        assert_same fatal_entry(messages).exception, report.error
        assert report.handled
        assert_equal :warning, report.severity
      else
        assert_no_error_reported { stream }
      end
    end
  end
end
