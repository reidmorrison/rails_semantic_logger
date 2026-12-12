require "active_support/log_subscriber"
require "action_mailer"

# This subscriber is a reimplementation of Rails' own ActionMailer::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actionmailer/lib/action_mailer/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actionmailer/lib/action_mailer/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actionmailer/lib/action_mailer/log_subscriber.rb
#
module RailsSemanticLogger
  module ActionMailer
    class LogSubscriber < ::ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      # The application's, to find the application code that sent the mail.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      def deliver(event)
        # Rails gates this event with `subscribe_log_level :deliver, :debug`, so the upstream
        # subscriber only runs when the logger is at debug level (or lower). Match that here.
        return unless logger.debug?

        ex = event.payload[:exception_object]
        if ex
          log_with_formatter event: event, level: :error do |_fmt|
            {message: "Error delivering mail", exception: ex, duration: event.duration}
          end
        else
          message =
            if event.payload[:perform_deliveries]
              "Delivered mail"
            else
              "Skipped delivery of mail as `perform_deliveries` is false"
            end

          log_with_formatter event: event do |_fmt|
            {message: message, duration: event.duration}
          end
        end
      end

      # An email was generated.
      def process(event)
        # Rails gates this event with `subscribe_log_level :process, :debug` and emits the message
        # at debug level. Match both the gating and the level here.
        return unless logger.debug?

        mailer = event.payload[:mailer]
        action = event.payload[:action]
        log_with_formatter event: event, level: :debug do |_fmt|
          {
            message:  "#{mailer}##{action}: processed outbound mail",
            duration: event.duration,
            payload:  {gc_time: event.gc_time.round(2)}
          }
        end
      end

      private

      class EventFormatter
        def initialize(event:)
          @event = event
        end

        # The fields that the event has: the process event names only the mailer, its action and its
        # arguments, and the deliver event neither the action nor the arguments, so a field that the
        # event lacks is left out, rather than logged as nil.
        def payload
          p = event.payload
          {}.tap do |h|
            h[:event_name]         = event.name
            h[:mailer]             = mailer
            h[:action]             = action
            h[:message_id]         = p[:message_id]
            h[:perform_deliveries] = p[:perform_deliveries]
            h[:subject]            = p[:subject]
            h[:to]                 = p[:to]
            h[:from]               = p[:from]
            h[:bcc]                = p[:bcc]
            h[:cc]                 = p[:cc]
            h[:date]               = date
            # Rails dumps the full encoded message at debug level via `debug { event.payload[:mail] }`.
            # The `deliver` event is debug-gated, so include it here whenever it is present.
            h[:mail]               = p[:mail]
            h[:args]               = formatted_args
          end.compact
        end

        def date
          event.payload[:date].to_time.utc if event.payload[:date].respond_to?(:to_time)
        end

        private

        attr_reader :event

        def mailer
          event.payload[:mailer]
        end

        def action
          event.payload[:action]
        end

        def formatted_args
          return unless event.payload[:args].present?

          RailsSemanticLogger::LoggedArguments.json(event.payload[:args])
        end
      end

      # The block returns the entry's :message, an optional :exception and :duration, and an optional
      # :payload of fields of its own, merged on top of the event's fields.
      def log_with_formatter(event:, level: :info)
        fmt   = EventFormatter.new(event: event)
        msg   = yield fmt
        extra = msg.delete(:payload) || {}
        logger.public_send(level, **msg, payload: fmt.payload.merge(extra), call_site: call_site(event, level))
      end

      # Returns the call site of an entry about the event logged at the level, or nil when it records
      # none: the application code on the stack, such as the code that called deliver_now, else where
      # the mailer defines the action that built the mail, as for mail delivered by a job, else false,
      # so that the entry records no call site rather than Active Support's frame.
      def call_site(event, level)
        return unless RailsSemanticLogger.call_site?(logger, level)

        RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner).call_site ||
          mailer_action_call_site(event.payload) || false
      end

      # Only the process event names the action.
      def mailer_action_call_site(payload)
        mailer = payload[:mailer].is_a?(String) ? payload[:mailer].safe_constantize : nil
        RailsSemanticLogger.method_call_site(mailer, payload[:action]) if mailer && payload[:action]
      end

      def logger
        ::ActionMailer::Base.logger
      end

      # Both of its events, a delivery and a mailer action, are logged only while the logger logs at
      # :debug, as Rails does.
      def log_level_of(_name)
        :debug
      end
    end
  end
end
