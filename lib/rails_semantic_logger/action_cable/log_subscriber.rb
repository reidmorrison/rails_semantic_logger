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

      # The application's, to find the application code behind an entry (see #call_site).
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      # Action Cable logs each of these events at :debug only, before it happens, so they are logged at
      # :debug, as it finishes, with how long it took.
      LOG_LEVELS = %w[
        perform_action transmit transmit_subscription_confirmation transmit_subscription_rejection broadcast
      ].to_h { |event| ["#{event}.action_cable", :debug] }.freeze

      # A channel performed an action that a client asked for. Its arguments are logged, filtered, as
      # Action Cable logs them, without the name of the action, which is in the payload. An action that
      # raised is logged as "Failed to perform" with only its `exception_class`. The exception itself
      # is logged once, with its backtrace, unless the channel's `rescue_from` handled it: up to Rails
      # 8.1 by the "Could not execute command" entry (Subscriptions patch), and on Rails 8.2 by Rails'
      # own "Could not handle incoming message" text line, unless the connection's `rescue_from`
      # handled it. The entry records where the channel defines the action (see #action_call_site).
      def perform_action(event)
        return unless logger.debug?

        payload   = event.payload
        exception = payload[:exception]
        logger.debug(
          message:   "#{exception ? 'Failed to perform' : 'Performed'} #{payload[:channel_class]}##{payload[:action]}",
          payload:   {
            channel_class:   payload[:channel_class],
            action:          payload[:action],
            **arguments(payload[:data]),
            exception_class: exception&.first,
            gc_time:         event.gc_time.round(2)
          }.compact,
          duration:  event.duration,
          call_site: action_call_site(payload)
        )
      end

      # A channel sent a message to its subscriber, `via` a broadcasting that it streams from, or
      # directly. The message is logged, filtered and shortened (see LoggedData), as Action Cable logs
      # it at :debug.
      def transmit(event)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:   "#{payload[:channel_class]} transmitted",
          payload:   {
            channel_class: payload[:channel_class],
            via:           payload[:via],
            **LoggedData.payload(:data, payload[:data], filter)
          }.compact,
          duration:  event.duration,
          call_site: call_site
        )
      end

      # A channel confirmed a subscription, named by its identifier, filtered and bounded (see
      # LoggedData.subscription_identifier_payload).
      def transmit_subscription_confirmation(event)
        log_subscription(event, "confirmation")
      end

      # A channel rejected a subscription, named by its identifier, filtered and bounded (see
      # LoggedData.subscription_identifier_payload).
      def transmit_subscription_rejection(event)
        log_subscription(event, "rejection")
      end

      # A message was broadcast to every subscriber of a broadcasting. The message is logged, filtered
      # and shortened (see LoggedData), as Action Cable logs it at :debug, under "data", as the data that
      # a channel transmits is: not "message", which the CSRF entries of Action Controller log as a
      # String, as Rails names it. A broadcast is made by the server, outside any connection, so it
      # carries no connection's log tags.
      def broadcast(event)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:   "Broadcast",
          payload:   {
            broadcasting: payload[:broadcasting],
            **LoggedData.payload(:data, payload[:message], filter)
          }.compact,
          duration:  event.duration,
          call_site: call_site
        )
      end

      private

      def log_subscription(event, kind)
        return unless logger.debug?

        payload = event.payload
        logger.debug(
          message:   "#{payload[:channel_class]} transmitted the subscription #{kind}",
          payload:   {
            channel_class: payload[:channel_class],
            **LoggedData.subscription_identifier_payload(payload[:identifier], filter)
          }.compact,
          duration:  event.duration,
          call_site: call_site
        )
      end

      # Returns the call site of an entry logged at :debug, or nil when the entry records none (see
      # RailsSemanticLogger.call_site?): the application code on the stack, such as a channel's action
      # that transmitted a message, or the code that broadcast one (see
      # RailsSemanticLogger::ApplicationFrame.on_stack), else false, so that the entry records no call
      # site rather than Active Support's or Action Cable's frame, as for a subscription that Action
      # Cable confirms, or a message that it transmits from a broadcasting that a channel streams from.
      def call_site
        return unless RailsSemanticLogger.call_site?(logger, :debug)

        RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner).call_site || false
      end

      # Returns the call site of the entry of a performed action, or nil when the entry records none:
      # where the channel defines the action (see RailsSemanticLogger.method_call_site), since the
      # action has returned once the event is logged, else false.
      def action_call_site(payload)
        return unless RailsSemanticLogger.call_site?(logger, :debug)

        channel = payload[:channel_class].is_a?(String) ? payload[:channel_class].safe_constantize : nil
        (channel && payload[:action] && RailsSemanticLogger.method_call_site(channel, payload[:action])) || false
      end

      # The payload fields of the arguments of an action (see LoggedData), without the name of the
      # action, as Rails logs them; none when it has no other.
      def arguments(data)
        return LoggedData.payload(:data, data, filter) unless data.is_a?(Hash)

        arguments = data.except("action")
        arguments.empty? ? {} : LoggedData.payload(:data, arguments, filter)
      end

      # The filter of Action Cable's configuration, which LoggedData builds once for each set of filter
      # parameters.
      def filter
        LoggedData.filter(::ActionCable::Server::Base.config)
      end

      # The logger of Action Cable, the one instance through which it logs, read on each event rather
      # than kept, as the engine gives it to Action Cable only once Action Cable loads. Its level
      # silences these entries. Each connection's logger is a proxy of this one that adds the
      # connection's log tags: the Channel patch (extensions/action_cable/logging.rb) applies those tags
      # while a channel's event is instrumented, so that its entry here carries them too.
      def logger
        ::ActionCable::Server::Base.logger
      end

      def log_level_of(name)
        LOG_LEVELS[name]
      end
    end
  end
end
