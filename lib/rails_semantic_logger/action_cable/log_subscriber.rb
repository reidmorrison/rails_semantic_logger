require "active_support/log_subscriber"

# Action Cable has no log subscriber of its own: it logs what happens directly, through its logger,
# and also instruments these events. This subscriber logs the events instead, with their values in
# the payload, and RailsSemanticLogger::ActionCable::Logging (extensions/action_cable/logging.rb)
# removes the lines that Action Cable logs about the same events. When Rails changes what Action
# Cable logs about them, those changes must be brought across here. Compare against the upstream
# source for each supported Rails version:
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actioncable/lib/action_cable/channel/base.rb
#              https://github.com/rails/rails/blob/8-1-stable/actioncable/lib/action_cable/server/broadcasting.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actioncable/lib/action_cable/channel/base.rb
#              https://github.com/rails/rails/blob/8-0-stable/actioncable/lib/action_cable/server/broadcasting.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actioncable/lib/action_cable/channel/base.rb
#              https://github.com/rails/rails/blob/7-2-stable/actioncable/lib/action_cable/server/broadcasting.rb
#
module RailsSemanticLogger
  module ActionCable
    class LogSubscriber < ::ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      # Action Cable logs each of these events at :debug only, before it happens, so they are logged at
      # :debug, as it finishes, with how long it took.
      LOG_LEVELS = %w[
        perform_action transmit transmit_subscription_confirmation transmit_subscription_rejection broadcast
      ].to_h { |event| ["#{event}.action_cable", :debug] }.freeze

      # A channel performed an action that a client asked for. Its arguments are logged, filtered, as
      # Action Cable logs them, without the name of the action, which is in the payload.
      def perform_action(event)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:  "Performed #{payload[:channel_class]}##{payload[:action]}",
          payload:  {
            channel_class: payload[:channel_class],
            action:        payload[:action],
            data:          arguments(payload[:data])
          }.compact,
          duration: event.duration
        )
      end

      # A channel sent a message to its subscriber, `via` a broadcasting that it streams from, or
      # directly. The message is logged, filtered, as Action Cable logs it at :debug.
      def transmit(event)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:  "#{payload[:channel_class]} transmitted",
          payload:  {
            channel_class: payload[:channel_class],
            via:           payload[:via],
            data:          LoggedData.data(payload[:data], filter)
          }.compact,
          duration: event.duration
        )
      end

      # A channel confirmed a subscription. Rails 7.2 does not name its identifier.
      def transmit_subscription_confirmation(event)
        log_subscription(event, "confirmation")
      end

      # A channel rejected a subscription. Rails 7.2 does not name its identifier.
      def transmit_subscription_rejection(event)
        log_subscription(event, "rejection")
      end

      # A message was broadcast to every subscriber of a broadcasting. The message is logged, filtered,
      # as Action Cable logs it at :debug.
      def broadcast(event)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:  "Broadcast",
          payload:  {broadcasting: payload[:broadcasting], message: LoggedData.data(payload[:message], filter)}.compact,
          duration: event.duration
        )
      end

      private

      def log_subscription(event, kind)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:  "#{payload[:channel_class]} transmitted the subscription #{kind}",
          payload:  {
            channel_class: payload[:channel_class],
            identifier:    LoggedData.identifier(payload[:identifier], filter)
          }.compact,
          duration: event.duration
        )
      end

      # The arguments of an action, filtered, without the name of the action, as Rails logs them.
      def arguments(data)
        return data unless data.is_a?(Hash)

        arguments = data.except("action")
        LoggedData.data(arguments, filter) unless arguments.empty?
      end

      def filter
        LoggedData.filter(::ActionCable::Server::Base.config)
      end

      # The logger of Action Cable, the one instance through which it logs, read on each event rather
      # than kept, as the engine gives it to Action Cable only once Action Cable loads.
      def logger
        ::ActionCable::Server::Base.logger
      end

      def log_level_of(name)
        LOG_LEVELS[name]
      end
    end
  end
end
