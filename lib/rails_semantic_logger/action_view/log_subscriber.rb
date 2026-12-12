require "active_support/log_subscriber"

# This subscriber is a reimplementation of Rails' own ActionView::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.2: https://github.com/rails/rails/blob/main/actionview/lib/action_view/log_subscriber.rb
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actionview/lib/action_view/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actionview/lib/action_view/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actionview/lib/action_view/log_subscriber.rb
#
# As of these versions the upstream subscriber is identical across 7.2, 8.0, and 8.1, so no
# version-specific behavior is required here. On 8.2 Rails' text subscriber is fed by the event
# reporter, and its "Rendering" line comes from its `render_start` handler, which the structured
# subscriber's Start reports only in the event reporter's debug mode.
#
# Rails 8.1 also names the fields of its events in:
#
#   https://github.com/rails/rails/blob/8-1-stable/actionview/lib/action_view/structured_event_subscriber.rb
#
module RailsSemanticLogger
  module ActionView
    # Output Semantic logs from Action View.
    class LogSubscriber < ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      VIEWS_PATTERN = %r{^app/views/}

      # The application's, to find the application code that rendered a template: the action, or
      # the template that rendered a partial.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      class << self
        attr_reader :rendered_log_level

        # Sets the level of the render entries, "Rendering" and "Rendered", such as :info. Refuses a
        # level that Semantic Logger does not know, as `Start` logs at it from the code that renders,
        # so that a mistake fails here, as the application starts, rather than every render.
        def rendered_log_level=(level)
          @rendered_log_level = SemanticLogger.normalize_level(level)
        end

        # Looked up on each event, as the other subscribers look up theirs, rather than when this file
        # loads: referencing ActionView::Base loads it, and Rails 8.2+ reports that when it happens
        # before the application has initialized.
        def logger
          ::ActionView::Base.logger
        end

        # Returns the template's path relative to app/views, or else to Rails.root, as Rails logs it.
        def from_rails_root(string)
          string = string.sub(rails_root, "")
          string.sub!(VIEWS_PATTERN, "")
          string
        end

        # Returns the call site of a render entry that the logger logs at the level, or nil when it
        # records none: the application code that rendered the template, such as the action that
        # called render, or the template that rendered a partial. False when there is none, as for a
        # template that Rails renders once the action has returned, even inside an around_action, so
        # that the entry records no call site rather than Active Support's frame (see ApplicationFrame).
        def call_site(logger, level)
          return unless RailsSemanticLogger.call_site?(logger, level)

          RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner).call_site || false
        end

        private

        def rails_root
          @rails_root ||= "#{Rails.root}/"
        end
      end

      def render_template(event)
        return unless should_log?

        payload           = {identifier: from_rails_root(event.payload[:identifier])}
        payload[:layout]  = from_rails_root(event.payload[:layout]) if event.payload[:layout]
        payload[:gc_time] = event.gc_time.round(2)

        logger.measure(
          self.class.rendered_log_level,
          "Rendered",
          payload:   payload,
          duration:  event.duration,
          call_site: call_site
        )
      end

      def render_partial(event)
        return unless should_log?

        payload             = {identifier: from_rails_root(event.payload[:identifier])}
        payload[:layout]    = from_rails_root(event.payload[:layout]) if event.payload[:layout]
        payload[:cache_hit] = event.payload[:cache_hit] unless event.payload[:cache_hit].nil?
        payload[:gc_time]   = event.gc_time.round(2)

        logger.measure(
          self.class.rendered_log_level,
          "Rendered",
          payload:   payload,
          duration:  event.duration,
          call_site: call_site
        )
      end

      def render_layout(event)
        return unless should_log?

        payload = {
          identifier: from_rails_root(event.payload[:identifier]),
          gc_time:    event.gc_time.round(2)
        }

        logger.measure(
          self.class.rendered_log_level,
          "Rendered layout",
          payload:   payload,
          duration:  event.duration,
          call_site: call_site
        )
      end

      def render_collection(event)
        return unless should_log?

        identifier = event.payload[:identifier] || "templates"

        payload              = {identifier: from_rails_root(identifier)}
        payload[:layout]     = from_rails_root(event.payload[:layout]) if event.payload[:layout]
        payload[:count]      = event.payload[:count]
        payload[:cache_hits] = event.payload[:cache_hits] if event.payload[:cache_hits]
        payload[:gc_time]    = event.gc_time.round(2)

        logger.measure(
          self.class.rendered_log_level,
          "Rendered",
          payload:   payload,
          duration:  event.duration,
          call_site: call_site
        )
      end

      # Logs "Rendering" as a template or layout starts to render, at the rendered level, as the
      # "Rendered" entries are, so that `config.rails_semantic_logger.rendered` shows both. Rails' own
      # Start logs them at :debug whatever the level of its "Rendered" lines.
      #
      # Active Support may leave it out of the render events below that level (see
      # SilencedBelowLevel).
      class Start
        include RailsSemanticLogger::SilencedBelowLevel

        def start(name, _id, payload)
          return unless %w[render_template.action_view render_layout.action_view].include?(name)

          qualifier      = " layout" if name == "render_layout.action_view"
          entry          = {identifier: LogSubscriber.from_rails_root(payload[:identifier])}
          entry[:layout] = LogSubscriber.from_rails_root(payload[:layout]) if payload[:layout]
          level          = log_level_of(name)

          logger.public_send(level, message: "Rendering#{qualifier}", payload: entry, call_site: call_site(level))
        end

        def finish(name, id, payload)
        end

        private

        # The rendered level, which the log subscriber owns, as it is set now.
        def log_level_of(_name)
          LogSubscriber.rendered_log_level
        end

        def logger
          LogSubscriber.logger
        end

        def call_site(level)
          LogSubscriber.call_site(logger, level)
        end
      end

      def self.attach_to(*)
        %w[render_template.action_view render_layout.action_view].each do |name|
          detach_start_listeners(name)
          ActiveSupport::Notifications.subscribe(name, RailsSemanticLogger::ActionView::LogSubscriber::Start.new)
        end

        super
      end

      # Detaches the listeners that log "Rendering" when a render starts, Rails' own and any this
      # subscriber attached before, and no other: the render events also reach the metrics, Rails'
      # structured event subscriber, and any the application or another gem attached.
      def self.detach_start_listeners(name)
        ActiveSupport::Notifications.notifier.all_listeners_for(name).each do |listener|
          next unless start_listener?(listener.delegate)

          ActiveSupport::Notifications.unsubscribe(listener)
        end
      end

      def self.start_listener?(delegate)
        delegate.is_a?(RailsSemanticLogger::ActionView::LogSubscriber::Start) ||
          (defined?(::ActionView::LogSubscriber::Start) && delegate.is_a?(::ActionView::LogSubscriber::Start))
      end

      private_class_method :detach_start_listeners, :start_listener?

      @rendered_log_level = :debug

      private

      def should_log?
        logger.send("#{self.class.rendered_log_level}?")
      end

      def from_rails_root(string)
        self.class.from_rails_root(string)
      end

      def logger
        self.class.logger
      end

      # Every render is logged at the rendered level, which the application can change at any time,
      # as are the "Rendering" entries, which are Start's.
      def log_level_of(_name)
        self.class.rendered_log_level
      end

      def call_site
        self.class.call_site(logger, self.class.rendered_log_level)
      end
    end
  end
end
