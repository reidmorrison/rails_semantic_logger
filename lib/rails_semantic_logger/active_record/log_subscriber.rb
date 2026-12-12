# This subscriber is a reimplementation of Rails' own ActiveRecord::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.2: https://github.com/rails/rails/blob/main/activerecord/lib/active_record/log_subscriber.rb
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/activerecord/lib/active_record/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/activerecord/lib/active_record/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/activerecord/lib/active_record/log_subscriber.rb
#
# The upstream subscriber is functionally identical across Rails 7.2, 8.0, and 8.1 for everything
# that affects structured output. The only differences between those versions are in the internal
# `query_source_location` helper, which finds the "↳ source" that `verbose_query_logs` adds below
# each debug line, and a `:nodoc:` comment. Rails 7.2 and 8.0 walk `Thread.each_caller_location`
# with the backtrace cleaner's `clean_frame`, and 8.1 calls the cleaner's `first_clean_frame`, which
# does the same. This subscriber walks the frames with `RailsSemanticLogger::ApplicationFrame`, as
# 7.2 and 8.0 do, on every version, and records the frame as the entry's call site rather than in
# its payload: at any level while `verbose_query_logs` is on, and otherwise at and above
# SemanticLogger.call_site_level. As a result no version-specific behavior is required here.
#
# As of Rails 8.1 there is also a parallel ActiveRecord::StructuredEventSubscriber (it emits
# structured events to Rails.event rather than text to Rails.logger). It is the authoritative,
# Rails-maintained reference for field names and payload shape; the fields below (e.g. :lock_wait,
# and the strict_loading_violation payload's :owner, :class and :name) follow it, though the binds
# are a Hash keyed by column here rather than its Array. We do not use it (see CLAUDE.md), but diff
# against it when adding fields:
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/activerecord/lib/active_record/structured_event_subscriber.rb
module RailsSemanticLogger
  module ActiveRecord
    class LogSubscriber < ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      IGNORE_PAYLOAD_NAMES = %w[SCHEMA EXPLAIN].freeze

      # The application's, as Rails gives its own Active Record log subscriber for verbose_query_logs.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      # The levels a slow query can be logged at: above :debug, where every query is logged.
      SLOW_QUERY_LOG_LEVELS = %i[info warn error fatal].freeze

      class << self
        # [Numeric|nil] How long, in milliseconds, a query takes before it is slow: it is then logged
        # at slow_query_log_level, with where it ran, rather than at :debug. nil: no query is slow.
        attr_reader :slow_query_duration

        # [Symbol] The level a slow query is logged at, :info or above: :warn unless another is set.
        attr_reader :slow_query_log_level

        # An ActiveSupport::Duration, such as 0.5.seconds, is taken in milliseconds.
        def slow_query_duration=(duration)
          ms = duration.is_a?(::ActiveSupport::Duration) ? duration.in_milliseconds : duration
          unless ms.nil? || (ms.is_a?(Numeric) && ms.real? && ms.finite? && !ms.negative?)
            raise(ArgumentError, "slow_query_duration must be nil, an ActiveSupport::Duration, or a number of " \
                                 "milliseconds, zero or more, not #{duration.inspect}")
          end

          @slow_query_duration = ms
        end

        # nil sets the default level, :warn.
        def slow_query_log_level=(level)
          normalized = level.nil? ? :warn : known_level(level)
          unless SLOW_QUERY_LOG_LEVELS.include?(normalized)
            raise(ArgumentError,
                  "slow_query_log_level must be one of #{SLOW_QUERY_LOG_LEVELS.inspect}, not #{level.inspect}")
          end

          @slow_query_log_level = normalized
        end

        private

        # The level as a Symbol, or nil for one that Semantic Logger does not know.
        def known_level(level)
          SemanticLogger.normalize_level(level)
        rescue ArgumentError
          nil
        end
      end

      self.slow_query_duration  = nil
      self.slow_query_log_level = nil

      # Logs a strict loading violation, which Active Record reports instead of raising while
      # `action_on_strict_loading_violation` is :log, at :warn, with where it happened, whatever
      # verbose_query_logs and SemanticLogger.call_site_level are. Rails' own subscriber logs it at
      # :debug, which is not logged in production, where an N+1 query is most costly.
      def strict_loading_violation(event)
        return unless logger.warn?

        payload    = event.payload
        owner      = payload[:owner]
        reflection = payload[:reflection]

        log_payload = {owner: owner.name, name: reflection.name}
        log_payload[:class] = reflection.klass.name unless reflection.polymorphic?

        logger.warn(
          message:   reflection.strict_loading_violation_message(owner),
          payload:   log_payload,
          call_site: call_site(:warn, always: true)
        )
      end

      # Logs a query at :debug, or a slow one at slow_query_log_level, with where it ran, whatever
      # verbose_query_logs and SemanticLogger.call_site_level are, so that a slow query is found where
      # :debug is not logged, as in production.
      def sql(event)
        slow  = slow?(event)
        level = slow ? self.class.slow_query_log_level : :debug
        return unless logger.public_send(PREDICATES.fetch(level))

        payload = event.payload
        name    = payload[:name]
        return if IGNORE_PAYLOAD_NAMES.include?(name)

        log_payload          = {sql: payload[:sql]}
        log_payload[:binds]  = bind_values(payload) unless (payload[:binds] || []).empty?
        log_payload[:cached] = true if payload[:cached]
        if payload[:async]
          log_payload[:async]     = true
          log_payload[:lock_wait] = payload[:lock_wait] if payload[:lock_wait]
        end

        logger.public_send(
          level,
          message:   name,
          payload:   log_payload,
          duration:  event.duration,
          call_site: call_site(level, always: slow)
        )
      end

      private

      # Whether the query took at least slow_query_duration.
      def slow?(event)
        duration = self.class.slow_query_duration
        duration ? event.duration >= duration : false
      end

      # Returns the call site of the entry: the application code that ran the query, or that triggered
      # the strict loading violation. Semantic Logger records a call site supplied here at any level, so
      # it is looked for always, as for a slow query or a strict loading violation, while
      # `verbose_query_logs` is on, which is where Rails logs its "↳ source" line, or while the entry's
      # level is at or above SemanticLogger.call_site_level. Otherwise, and when no application code
      # ran the query, false, so that the entry records no call site rather than Active Support's frame.
      def call_site(level = :debug, always: false)
        return false unless always || ::ActiveRecord.verbose_query_logs || RailsSemanticLogger.call_site?(logger, level)

        RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner).call_site || false
      end

      # When multiple values are received for a single bound field, it is converted into an array
      def add_bind_value(binds, key, value)
        key = key.downcase.to_sym

        value      = (Array(binds[key]) << value) if binds.key?(key)
        binds[key] = value
      end

      def logger
        ::ActiveRecord::Base.logger
      end

      # Queries are logged at :debug, and slow ones at slow_query_log_level, above :debug, while
      # slow_query_duration is set. A strict loading violation is logged at :warn.
      def log_level_of(name)
        return :warn if name == "strict_loading_violation.active_record"

        name == "sql.active_record" && self.class.slow_query_duration ? self.class.slow_query_log_level : :debug
      end

      def bind_values(payload)
        binds         = {}
        casted_params = type_casted_binds(payload[:type_casted_binds])
        payload[:binds].each_with_index do |attr, i|
          name  = bind_name(attr)
          value = render_bind(attr, filter(name, casted_params[i]))
          # Binds without a column name (casted binds: plain values, as passed to `select_all`) are
          # keyed by their parameter position, `$1`, `$2`, ..., as Rails 8.2 does.
          add_bind_value(binds, name || "$#{i + 1}", value)
        end
        binds
      end

      # The column name a bind is filtered and logged under, or nil when it has none.
      # Rails 7.2 to 8.1 also filter by the name of any bind that responds to `name`, including
      # `[column, value]` pairs, so those keep their name here and are filtered on every version.
      # A Symbol responds to `name` too, but as a bind it is a plain value, not a column.
      def bind_name(attr)
        if attr.is_a?(Array)
          column = attr.first
          column.name if column.respond_to?(:name)
        elsif attr.respond_to?(:name) && !attr.is_a?(Symbol)
          attr.name
        end
      end

      def render_bind(attr, value)
        return value unless attr.is_a?(ActiveModel::Attribute) && attr.type.binary? && attr.value

        "<#{attr.value_for_database.to_s.bytesize} bytes of binary data>"
      end

      # Filter sensitive bind values using the same parameter filter Rails uses for ActiveRecord,
      # which is derived from ActiveRecord::Base.filter_attributes (config.filter_parameters).
      def filter(name, value)
        return value if name.nil?

        plain_mask(::ActiveRecord::Base.inspection_filter.filter_param(name.to_s, value))
      end

      # Returns the filtered value with Active Record's mask, a delegator to the String "[FILTERED]",
      # as a plain String for clean structured output, wherever it is in the value. Anything else is
      # returned as the filter returned it: a copy, even when nothing was filtered, for an Array, or
      # with a Proc in the filter parameters.
      def plain_mask(value)
        case value
        when Delegator then value.to_s
        when Hash      then value.transform_values { |nested| plain_mask(nested) }
        when Array     then value.map { |nested| plain_mask(nested) }
        else value
        end
      end

      def type_casted_binds(casted_binds)
        casted_binds.respond_to?(:call) ? casted_binds.call : casted_binds
      end
    end
  end
end
