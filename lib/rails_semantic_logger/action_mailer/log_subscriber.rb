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

      # The highest level at which each event can be logged: :error for a delivery, whose failure is
      # an error, though one that succeeded is logged only at :debug, and :debug for a mailer action.
      LOG_LEVELS = {"deliver.action_mailer" => :error, "process.action_mailer" => :debug}.freeze

      # Rails logs a delivery only while its logger logs at :debug (`subscribe_log_level :deliver,
      # :debug`), a failure included. This subscriber logs a failed delivery as an error whatever the
      # level, while a delivery that succeeded or was skipped is logged, at :info as Rails logs it,
      # only while the logger logs at :debug. The mail's subject, addresses and date, and the encoded
      # mail, are logged only while the logger logs at :debug, as Rails logs them only then, so that
      # below :debug the error of a failed delivery names the mail by its message id alone, as Rails'
      # line about a failed delivery does (see EventFormatter#payload).
      def deliver(event)
        ex = event.payload[:exception_object]
        if ex
          log_with_formatter event: event, level: :error do |_fmt|
            {message: "Error delivering mail", exception: ex, duration: event.duration}
          end
        elsif logger.debug?
          message =
            if event.payload[:perform_deliveries]
              "Delivered mail"
            else
              "Skipped delivery of mail as `perform_deliveries` is false"
            end

          log_with_formatter event: event, level: :info do |_fmt|
            {message: message, duration: event.duration}
          end
        end
      end

      # An email was generated.
      def process(event)
        # Logged at :debug, as Rails logs it.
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

        # The fields that the event has: the process event names only the mailer and its action, and
        # the deliver event not the action, so a field that the event lacks is left out, rather than
        # logged as nil. The mailer's arguments are never logged, as Rails never logs them.
        #
        # With details, the mail's subject, its addresses (to, from, cc, bcc), its date and the encoded
        # mail too, which Rails logs only at :debug. Without, only the fields that name the mail and its
        # delivery: the event, the mailer, the message id and whether deliveries are performed.
        def payload(details: true)
          fields = {
            event_name:         event.name,
            mailer:             mailer,
            action:             action,
            message_id:         event.payload[:message_id],
            perform_deliveries: event.payload[:perform_deliveries]
          }
          fields.merge!(mail_details) if details
          fields.compact
        end

        def date
          event.payload[:date].to_time.utc if event.payload[:date].respond_to?(:to_time)
        end

        private

        attr_reader :event

        def mail_details
          p = event.payload
          {subject: p[:subject], to: p[:to], from: p[:from], bcc: p[:bcc], cc: p[:cc], date: date, mail: p[:mail]}
        end

        def mailer
          event.payload[:mailer]
        end

        def action
          event.payload[:action]
        end
      end

      # The block returns the entry's :message, an optional :exception and :duration, and an optional
      # :payload of fields of its own, merged on top of the event's fields: with the mail's details only
      # while the logger logs at :debug, as Rails logs them (see EventFormatter#payload).
      # Builds nothing when the logger would not log the entry.
      def log_with_formatter(event:, level:)
        return unless logger.public_send(:"#{level}?")

        fmt     = EventFormatter.new(event: event)
        msg     = yield fmt
        extra   = msg.delete(:payload) || {}
        payload = fmt.payload(details: logger.debug?).merge(extra)
        logger.public_send(level, **msg, payload: payload, call_site: call_site(event, level))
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

      def log_level_of(name)
        LOG_LEVELS[name]
      end
    end
  end
end
