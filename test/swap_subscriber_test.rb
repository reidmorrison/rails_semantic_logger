require_relative "test_helper"

# RailsSemanticLogger.swap_subscriber detaches each of Rails' text log subscribers that this gem
# replaces, so that no event is logged twice: from ActiveSupport::Notifications, and on Rails 8.2,
# where they are fed by the structured event subscribers, from ActiveSupport.event_reporter.
class SwapSubscriberTest < Minitest::Test
  SWAPPED = {
    "ActiveRecord::LogSubscriber"     => RailsSemanticLogger::ActiveRecord::LogSubscriber,
    "ActionView::LogSubscriber"       => RailsSemanticLogger::ActionView::LogSubscriber,
    "ActionController::LogSubscriber" => RailsSemanticLogger::ActionController::LogSubscriber,
    "ActionMailer::LogSubscriber"     => RailsSemanticLogger::ActionMailer::LogSubscriber,
    "ActiveJob::LogSubscriber"        => RailsSemanticLogger::ActiveJob::LogSubscriber,
    "ActiveStorage::LogSubscriber"    => RailsSemanticLogger::ActiveStorage::LogSubscriber,
    "ActionDispatch::LogSubscriber"   => RailsSemanticLogger::ActionDispatch::LogSubscriber,
    "SolidQueue::LogSubscriber"       => RailsSemanticLogger::SolidQueue::LogSubscriber
  }.freeze

  describe "RailsSemanticLogger.swap_subscriber" do
    SWAPPED.each do |rails_name, ours|
      describe rails_name do
        let(:rails_class) { rails_name.safe_constantize || skip("#{rails_name} is not loaded") }

        # The events that Rails' subscriber logged, which ours logs instead.
        let(:patterns) do
          ActiveSupport::LogSubscriber.subscribers.grep(ours).flat_map { |subscriber| subscriber.patterns.keys }
        end

        it "attaches this gem's subscriber" do
          rails_class

          refute_empty patterns
        end

        it "leaves no listener of Rails' subscriber on ActiveSupport::Notifications" do
          rails_class

          assert_empty ActiveSupport::LogSubscriber.subscribers.grep(rails_class)
          patterns.each do |pattern|
            listeners = ActiveSupport::Notifications.notifier.all_listeners_for(pattern)
            delegates = listeners.map { |listener| listener.instance_variable_get(:@delegate) }

            assert_empty delegates.grep(rails_class), "#{rails_class} still listens to #{pattern}"
          end
        end

        it "leaves no subscriber of Rails' class on ActiveSupport.event_reporter" do
          unless defined?(ActiveSupport::EventReporter::LogSubscriber)
            skip "Rails before 8.2 has no event reporter log subscribers"
          end

          subscribers = ActiveSupport.event_reporter.subscribers.map { |entry| entry[:subscriber] }

          assert_empty subscribers.grep(rails_class)
        end
      end
    end
  end
end
