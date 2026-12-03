require "active_support/log_subscriber"

# This subscriber is a reimplementation of Rails' own ActiveStorage::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/activestorage/lib/active_storage/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/activestorage/lib/active_storage/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/activestorage/lib/active_storage/log_subscriber.rb
#
# The upstream subscriber is the same in Rails 7.2, 8.0, and 8.1, other than a `:nodoc:` comment.
# Rails writes the service, the duration, the key, the prefix, the checksum, whether the file exists,
# and the URL into its text. Here the message is fixed text, the duration is the entry's own, and the
# rest are in the payload, named as Rails 8.1's ActiveStorage::StructuredEventSubscriber names them,
# which is the reference for its field names (see CLAUDE.md):
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/activestorage/lib/active_storage/structured_event_subscriber.rb
#
# Rails 8.2 makes its subscriber an ActiveSupport::EventReporter::LogSubscriber, with the same events,
# levels and text, which RailsSemanticLogger.swap_subscriber unsubscribes from the event reporter.
module RailsSemanticLogger
  module ActiveStorage
    class LogSubscriber < ::ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      # The application's, to find the application code that stored or read the file.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      # The level that Rails logs each event at, with `subscribe_log_level`, and that each is logged at
      # here, as Rails logs no other level for any of them.
      LOG_LEVELS = {
        info:  %w[service_upload service_download service_streaming_download preview service_delete
                  service_delete_prefixed],
        debug: %w[service_exist service_url service_mirror]
      }.flat_map { |level, events| events.map { |event| ["#{event}.active_storage", level] } }.to_h.freeze

      # The fields of the event that are logged in the payload, in this order.
      FIELDS = %i[service key prefix checksum exist url].freeze

      def service_upload(event)
        log(event, "Uploaded file")
      end

      def service_download(event)
        log(event, "Downloaded file")
      end

      # Rails logs a streamed download as it does a download. Its event name tells them apart.
      def service_streaming_download(event)
        log(event, "Downloaded file")
      end

      def preview(event)
        log(event, "Previewed file")
      end

      def service_delete(event)
        log(event, "Deleted file")
      end

      def service_delete_prefixed(event)
        log(event, "Deleted files by key prefix")
      end

      def service_exist(event)
        log(event, "Checked if file exists")
      end

      def service_url(event)
        log(event, "Generated URL for file")
      end

      def service_mirror(event)
        log(event, "Mirrored file")
      end

      private

      # Logs the entry about the event at the level that Rails logs it, when the logger logs at it.
      def log(event, message)
        level = LOG_LEVELS.fetch(event.name)
        return unless logger.public_send(SilencedBelowLevel::PREDICATES.fetch(level))

        logger.public_send(
          level,
          message:   message,
          payload:   payload(event),
          duration:  event.duration,
          call_site: call_site(level)
        )
      end

      # The event's name, and only the fields that the event has, rather than nil for each of the
      # others: the service that Rails names each event's service by, such as "Disk" or "S3", in the
      # prefix of each line; the key of the file, or the prefix of the keys deleted; the checksum of
      # an upload or a mirror; whether the file exists; and the URL generated. `exist` is kept when
      # false.
      def payload(event)
        values = event.payload
        payload = {event_name: event.name}
        FIELDS.each { |field| payload[field] = values[field] unless values[field].nil? }
        payload
      end

      # Returns the call site of an entry logged at the level, or nil when it records none: the
      # application code on the stack, such as the code that attached the file, else false, so that
      # the entry records no call site rather than Active Storage's frame, as for a file stored or
      # analyzed by a job.
      def call_site(level)
        return unless RailsSemanticLogger.call_site?(logger, level)

        RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner).call_site || false
      end

      # Active Storage's own logger, which the engine gives a Semantic Logger logger of its own name,
      # unless the application configured config.active_storage.logger.
      def logger
        ::ActiveStorage.logger
      end

      def log_level_of(name)
        LOG_LEVELS[name]
      end
    end
  end
end
