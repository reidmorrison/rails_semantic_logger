require_relative "../test_helper"

module Metrics
  class ActionCableTest < Minitest::Test
    describe RailsSemanticLogger::Metrics::ActionCable do
      it "records through the logger of Action Cable, whose name is the meter" do
        assert_same ::ActionCable::Server::Base.logger, RailsSemanticLogger::Metrics::ActionCable.logger
        assert_equal "ActionCable", RailsSemanticLogger::Metrics::ActionCable.logger.name
      end

      let(:subscriber) { RailsSemanticLogger::Metrics::ActionCable.new }

      def record(name, payload)
        event = ActiveSupport::Notifications::Event.new("#{name}.action_cable", 5.seconds.ago, Time.zone.now, "1",
                                                        payload)
        semantic_logger_metrics { subscriber.public_send(name, event) }
      end

      it "records how long an action took, by channel and action" do
        metric = assert_metric(
          record(:perform_action, channel_class: "ChatChannel", action: :speak, data: {"password" => "secret"}),
          name:       "rails.action_cable.perform_action.duration",
          kind:       :histogram,
          unit:       "s",
          dimensions: {"code.function.name" => "ChatChannel#speak"}
        )

        assert_in_delta 5, metric.value, 0.5
      end

      it "records the error.type of an action that raised" do
        assert_metric(
          record(:perform_action, channel_class: "ChatChannel", action: :shout, exception_object: ArgumentError.new),
          name:       "rails.action_cable.perform_action.duration",
          dimensions: {"code.function.name" => "ChatChannel#shout", "error.type" => "ArgumentError"}
        )
      end

      it "records an anonymous channel without a function name" do
        assert_metric(
          record(:perform_action, channel_class: nil, action: :speak),
          name:       "rails.action_cable.perform_action.duration",
          dimensions: {}
        )
      end

      it "counts the messages broadcast, without their broadcasting" do
        assert_metric(
          record(:broadcast, broadcasting: "chat_42", message: {text: "hi"}),
          name:       "rails.action_cable.broadcasts",
          kind:       :counter,
          value:      1,
          unit:       "{broadcast}",
          dimensions: {}
        )
      end

      it "counts a broadcast that raised by its error.type" do
        assert_metric(
          record(:broadcast, broadcasting: "chat_42", exception: ["Redis::CannotConnectError", "refused"]),
          name:       "rails.action_cable.broadcasts",
          dimensions: {"error.type" => "Redis::CannotConnectError"}
        )
      end

      it "counts a subscription confirmed, by its channel" do
        assert_metric(
          record(:transmit_subscription_confirmation, channel_class: "ChatChannel", identifier: '{"room":"42"}'),
          name:       "rails.action_cable.subscriptions",
          kind:       :counter,
          value:      1,
          unit:       "{subscription}",
          dimensions: {"rails.action_cable.channel"             => "ChatChannel",
                       "rails.action_cable.subscription.status" => "confirmed"}
        )
      end

      it "counts a subscription rejected, by its channel" do
        assert_metric(
          record(:transmit_subscription_rejection, channel_class: "AdminChannel", identifier: '{"room":"42"}'),
          name:       "rails.action_cable.subscriptions",
          kind:       :counter,
          value:      1,
          unit:       "{subscription}",
          dimensions: {"rails.action_cable.channel"             => "AdminChannel",
                       "rails.action_cable.subscription.status" => "rejected"}
        )
      end

      it "counts a subscription to an anonymous channel without a channel" do
        assert_metric(
          record(:transmit_subscription_rejection, channel_class: nil),
          name:       "rails.action_cable.subscriptions",
          dimensions: {"rails.action_cable.subscription.status" => "rejected"}
        )
      end

      it "is attached to Action Cable's events" do
        metrics = semantic_logger_metrics(klass: RailsSemanticLogger::Metrics::ActionCable) do
          ActiveSupport::Notifications.instrument("perform_action.action_cable", channel_class: "ChatChannel",
                                                                                 action:        :speak) { nil }
        end

        assert_metric(metrics, name:       "rails.action_cable.perform_action.duration",
                               dimensions: {"code.function.name" => "ChatChannel#speak"})
      end

      it "is attached to the subscriptions confirmed and rejected" do
        metrics = semantic_logger_metrics(klass: RailsSemanticLogger::Metrics::ActionCable) do
          %w[transmit_subscription_confirmation transmit_subscription_rejection].each do |name|
            ActiveSupport::Notifications.instrument("#{name}.action_cable", channel_class: "ChatChannel") { nil }
          end
        end

        %w[confirmed rejected].each do |status|
          assert_metric(metrics, name:       "rails.action_cable.subscriptions",
                                 dimensions: {"rails.action_cable.channel"             => "ChatChannel",
                                              "rails.action_cable.subscription.status" => status})
        end
      end
    end
  end
end
