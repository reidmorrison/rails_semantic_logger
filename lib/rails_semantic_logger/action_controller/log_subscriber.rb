# This subscriber is a reimplementation of Rails' own ActionController::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.2: https://github.com/rails/rails/blob/main/actionpack/lib/action_controller/log_subscriber.rb
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actionpack/lib/action_controller/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actionpack/lib/action_controller/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actionpack/lib/action_controller/log_subscriber.rb
#
# Rails 8.1 also names the fields of its events in:
#
#   https://github.com/rails/rails/blob/8-1-stable/actionpack/lib/action_controller/structured_event_subscriber.rb
#
require_relative "logged_params"

module RailsSemanticLogger
  module ActionController
    class LogSubscriber < ActiveSupport::LogSubscriber
      # The key, in ActiveSupport::IsolatedExecutionState, of the class of the controller processing an
      # action in this thread or fiber, with those it replaced (see #enter_controller).
      CONTROLLER_KEY = :rails_semantic_logger_action_controller
      private_constant :CONTROLLER_KEY

      # The application's, as Rails 8.1+ gives its own Action Controller log subscriber, on every
      # supported Rails version: the backtraces logged here are relative to Rails.root and follow the
      # application's backtrace silencers.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      class << self
        attr_accessor :action_message_format, :processing_log_level

        # Forgets the controllers of the actions processed in this thread or fiber. Called as each unit
        # of work, such as a request, completes, so that the controller of an action whose Completed
        # event never came, as when another subscriber of its Processing event raised, does not name
        # the entries of the next one.
        def forget_controllers
          ActiveSupport::IsolatedExecutionState.delete(CONTROLLER_KEY)
        end
      end

      # Defaults to :debug so the Processing message is hidden in production. The engine raises it
      # to :info when `config.rails_semantic_logger.processing` is true.
      @processing_log_level = :debug

      # Also remembers the controller that processes the action until it completes, so that the
      # events that name no controller, such as a halted callback or sent data, log through its
      # logger, as the request's other entries do.
      def start_processing(event)
        enter_controller(controller_class(event.payload))
        logger = controller_logger(event)
        level  = self.class.processing_log_level
        logger&.send(level, call_site: call_site(event, logger, level, from_stack: false)) do
          action_message("Processing", event.payload)
        end
      end

      def process_action(event)
        log_completed(event)
      ensure
        leave_controller
      end

      def halted_callback(event)
        logger = controller_logger(event)
        logger&.info(call_site: call_site(event, logger, :info, from_stack: false)) do
          {
            message: "Filter chain halted as a callback rendered or redirected",
            payload: {filter: filter_name(event.payload[:filter])}
          }
        end
      end

      # Rails 8.1+ emits this event when an exception is handled by a `rescue_from` callback.
      # On earlier Rails versions the event is never instrumented, so this handler is dormant.
      # The exception is in the payload, as Rails' structured event names it, rather than the entry's
      # own, so that a handled exception, such as a record not found, logs only the first line of its
      # backtrace, as Rails does.
      def rescue_from_callback(event)
        logger    = controller_logger(event)
        exception = event.payload[:exception]
        return unless logger

        logger.info(call_site: RailsSemanticLogger.exception_call_site(exception, backtrace_cleaner, logger, :info)) do
          backtrace = exception.backtrace&.first
          backtrace = backtrace&.delete_prefix("#{Rails.root}/") if defined?(Rails.root) && Rails.root

          {
            message: "rescue_from handled exception",
            payload: {
              exception_class:     exception.class.name,
              exception_message:   exception.message,
              exception_backtrace: backtrace
            }
          }
        end
      end

      def send_file(event)
        logger = controller_logger(event)
        logger&.info(message: "Sent file", payload: {path: event.payload[:path]}, duration: event.duration,
                     call_site: call_site(event, logger, :info))
      end

      # Rails 8.1+ logs the source location of the redirect, a "↳ source" line, when
      # ActionDispatch.verbose_redirect_logs is on. The entry records its call site instead, at any
      # level, as it does at and above SemanticLogger.call_site_level.
      def redirect_to(event)
        logger  = controller_logger(event)
        verbose = ::ActionDispatch.respond_to?(:verbose_redirect_logs) && ::ActionDispatch.verbose_redirect_logs
        logger&.info(message: "Redirected to", payload: {location: event.payload[:location]},
                     call_site: call_site(event, logger, :info, always: verbose))
      end

      # Rails 8.1+ emits this event for a redirect to another host when
      # `config.action_controller.action_on_open_redirect = :notify`. Rails' text subscriber never
      # logs it: on Rails 8.1 nothing subscribes to it, and on Rails 8.2 only its
      # StructuredEventSubscriber reports it, to `Rails.event`. So it is logged here at :warn, the
      # level Rails uses for `action_on_open_redirect = :log`.
      def open_redirect(event)
        request = event.payload[:request]

        log_redirect_warning(
          event,
          message: "Open redirect detected",
          payload: {
            location:       event.payload[:location],
            request_method: request&.method,
            request_path:   request&.path
          }.compact
        )
      end

      # Rails 8.1+ emits this event for a path relative redirect, such as `redirect_to "foo"`, when
      # `config.action_controller.action_on_path_relative_redirect = :notify`. No Rails subscriber
      # logs it, so it is logged here at :warn, the level Rails uses for `:log`. Rails' message names
      # the URL, which is in the payload instead.
      def unsafe_redirect(event)
        log_redirect_warning(
          event,
          message: "Path relative URL redirect detected",
          payload: {url: event.payload[:url]}
        )
      end

      def send_data(event)
        logger = controller_logger(event)
        logger&.info(message: "Sent data", payload: {filename: event.payload[:filename]}, duration: event.duration,
                     call_site: call_site(event, logger, :info))
      end

      def unpermitted_parameters(event)
        logger = controller_logger(event)
        logger&.debug(call_site: call_site(event, logger, :debug)) do
          unpermitted_keys = event.payload[:keys]
          payload          = {unpermitted_keys: unpermitted_keys}
          # Rails includes the controller/action context alongside the rejected keys. Leave out the
          # request, as Rails' structured event subscriber does: it refers back to itself, so a JSON
          # formatter overflows the stack on it.
          payload[:context] = event.payload[:context].except(:request) if event.payload[:context]

          {message: "Unpermitted parameters", payload: payload}
        end
      end

      # Rails 8.2+ reports CSRF failures through these events instead of calling `logger.warn`
      # directly from RequestForgeryProtection. On earlier Rails versions the events are never
      # instrumented, so these handlers are dormant. Rails' own message, which can name the request's
      # origin and base URL, is in the payload's `message`, as Rails' structured event names it.
      def csrf_token_fallback(event)
        log_csrf_warning(event, "Falling back to CSRF token verification")
      end

      def csrf_request_blocked(event)
        log_csrf_warning(event, "CSRF request blocked")
      end

      def csrf_javascript_blocked(event)
        log_csrf_warning(event, "Cross-origin JavaScript request blocked")
      end

      %w[write_fragment read_fragment exist_fragment?
         expire_fragment expire_page write_page].each do |method|
        class_eval <<-METHOD, __FILE__, __LINE__ + 1
          def #{method}(event)
            return unless ::ActionController::Base.enable_fragment_cache_logging
            logger = controller_logger(event)
            logger&.info(call_site: call_site(event, logger, :info)) do
              # A fragment's key expanded, as in Rails' log, such as "views/pages/home:5f66.../home-orders".
              # A page, cached by actionpack-page_caching, has a path instead, which is logged as it is,
              # since expanding it would prefix ENV["RAILS_CACHE_ID"] or ENV["RAILS_APP_VERSION"].
              payload = event.payload
              logged  =
                if payload.key?(:key)
                  {key: ::ActiveSupport::Cache.expand_cache_key(payload[:key])}
                else
                  {path: payload[:path]}
                end
              {message: "#{method.to_s.humanize}", payload: logged, duration: event.duration}
            end
          end
        METHOD
      end

      private

      # Logs the Completed entry of the action.
      def log_completed(event)
        logger = controller_logger(event)
        logger&.info(call_site: call_site(event, logger, :info, from_stack: false)) do
          # `event.payload` is shared with every other subscriber on this notification, so we work on
          # a copy. A shallow `dup` is sufficient: only mutate `payload` via top-level key reassignment
          # (e.g. `payload[:format] = ...`) or by writing into a freshly-created hash (e.g. the `.except`
          # result below). Never mutate a nested object that still belongs to the original payload
          # (e.g. `payload[:foo][:bar] = ...` on an unduped key), or the change will leak back into the
          # shared payload and corrupt what other subscribers see.
          payload = event.payload.dup

          # Unused, but needed for Devise 401 status code monkey patch to still work.
          ::ActionController::Base.log_process_action(payload)

          if payload.key?(:params)
            params = LoggedParams.call(payload[:params])
            params.nil? ? payload.delete(:params) : payload[:params] = params
          end

          format           = payload[:format]
          payload[:format] = format.to_s.upcase if format.is_a?(Symbol)

          payload[:path]   = extract_path(payload[:path]) if payload.key?(:path)

          exception = payload.delete(:exception)
          # Leave the exception out of Completed, as Rails' own Completed line does.
          # ActionDispatch::DebugExceptions logs it, in an entry of its own, when it renders the
          # exception; it logs nothing when it raises the exception again (`show_exceptions` is :none,
          # or :rescuable for an exception that is not rescuable), or for a rescued response while
          # `config.action_dispatch.log_rescued_responses` is false. Its class still sets the status
          # when the action set none.
          payload.delete(:exception_object)
          if payload[:status].nil? && exception.present?
            exception_class_name = exception.first
            payload[:status]     = ::ActionDispatch::ExceptionWrapper.status_code_for_exception(exception_class_name)
          end

          # Rounds off the runtimes. For example, :view_runtime, :mongo_runtime, etc.
          payload.keys.each do |key|
            payload[key] = payload[key].to_f.round(2) if key.to_s =~ /(.*)_runtime/
          end

          payload[:cpu_time]  = event.cpu_time.round(2)
          payload[:idle_time] = event.idle_time.round(2)
          payload[:gc_time]   = event.gc_time.round(2)

          payload[:status_message] = ::Rack::Utils::HTTP_STATUS_CODES[payload[:status]] if payload[:status].present?

          payload.delete(:headers)
          payload.delete(:request)
          payload.delete(:response)

          {
            message:  action_message("Completed", event.payload),
            duration: event.duration,
            payload:  payload
          }
        end
      end

      # Returns the call site of an entry about the event logged at the level, or nil when the entry
      # records none (see RailsSemanticLogger.call_site?).
      #
      # With from_stack, for an event that the action itself causes, such as a redirect_to call, it
      # is the first frame of the application's code on the stack. Otherwise, or without one, it is
      # where the controller defines its action, since Rails reports events such as a completed
      # action once the action has returned. False when neither is known, so that the entry records
      # no call site rather than Active Support's frame.
      #
      # With always, it is found at any level that the logger logs, which Semantic Logger records for a
      # call site supplied here, rather than only at and above SemanticLogger.call_site_level.
      def call_site(event, logger, level, from_stack: true, always: false)
        return unless logger
        return unless always ? logger.public_send(:"#{level}?") : RailsSemanticLogger.call_site?(logger, level)

        frame = RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner) if from_stack
        frame&.call_site || action_call_site(event.payload) || false
      end

      # Returns [SemanticLogger::CallSite|nil] where the controller handling the event defines its
      # action. The processing and redirect events carry the request, which knows its controller; the
      # unpermitted parameters and CSRF events name the controller and action instead. The others,
      # such as a halted callback or sent data, name neither, and have none.
      def action_call_site(payload)
        controller = payload[:request]&.controller_instance
        return RailsSemanticLogger.method_call_site(controller.class, controller.action_name) if controller

        controller = controller_class(payload)
        action     = (payload[:context] || payload)[:action]
        RailsSemanticLogger.method_call_site(controller, action) if controller && action
      end

      # Returns the logger of the controller that emitted the event, or else of the controller
      # processing an action in this thread or fiber, or ActionController::Base.logger when there is
      # neither. Like Rails, which skips logging when there is no logger, callers must allow for nil.
      def controller_logger(event)
        (controller_class(event.payload) || current_controller)&.logger || ::ActionController::Base.logger
      end

      # The class of the controller that the event names, or nil when it names none. The processing and
      # CSRF events name it, and the unpermitted parameters event in its context; the redirect events
      # carry only the request, which knows the controller handling it. The fragment cache events name
      # the controller's `controller_name`, such as "articles", which is not a class. The others, such
      # as a halted callback, sent data or a `rescue_from`, name no controller.
      def controller_class(payload)
        name = (payload[:context] || payload)[:controller]
        return name.safe_constantize if name.is_a?(String)

        payload[:request]&.controller_instance&.class
      end

      # Remembers the class of the controller (or nil, when the event names none) as the one
      # processing an action in this thread or fiber, until #leave_controller, together with the one it
      # replaces: that of the action that dispatched this one in the same thread, if any. A frozen pair
      # that is never changed, as ActionController::Live gives the thread of its action a shallow copy
      # of this state.
      def enter_controller(controller)
        state                 = ActiveSupport::IsolatedExecutionState
        state[CONTROLLER_KEY] = [controller, state[CONTROLLER_KEY]].freeze
      end

      # Forgets the controller, as its action has completed, and remembers again the one it replaced.
      def leave_controller
        state                 = ActiveSupport::IsolatedExecutionState
        state[CONTROLLER_KEY] = state[CONTROLLER_KEY]&.last
      end

      # The class of the controller processing an action in this thread or fiber, or nil.
      def current_controller
        ActiveSupport::IsolatedExecutionState[CONTROLLER_KEY]&.first
      end

      # Removes framework and gem frames, leaving the application code that caused the event.
      #
      # When cleaning removes every frame, as for a redirect issued by an engine's controller, it
      # keeps instead the frames from the first one in a file that defines the controller's action,
      # or every frame when there is no such frame. They keep their gem paths shortened, and none is
      # silenced. Formatters show the first frame as the entry's file and line, so the entry still
      # shows where the action redirected.
      def clean_backtrace(backtrace, controller = nil)
        return unless backtrace

        cleaned = backtrace_cleaner.clean(backtrace)
        return cleaned unless cleaned.empty?

        prefixes    = action_files(controller).map { |file| "#{file}:" }
        from_action = backtrace.drop_while { |frame| prefixes.none? { |prefix| frame.to_s.start_with?(prefix) } }
        backtrace_cleaner.clean(from_action.presence || backtrace, :all)
      end

      # Returns the files that define the action the controller is handling: those of the action's
      # method, of any method that wraps it from a prepended module, and of any it overrides. Empty
      # when there is no controller or its action is not a method, as for an action that only renders
      # a template. A wrapper that replaces the method, instead of calling it with super, hides the
      # files below it.
      def action_files(controller)
        action = controller&.action_name
        return [] unless action

        method = controller.class.instance_method(action)
        files  = []
        while method
          files << method.source_location&.first
          method = method.super_method
        end
        files.compact
      rescue NameError
        []
      end

      # Logs a redirect event at :warn with the redirect's stack trace, cleaned by #clean_backtrace,
      # as the entry's backtrace. The backtrace goes with the log call rather than in a logging block's
      # result: since semantic_logger 5.2 a block cannot replace a backtrace the entry already has,
      # and the entry captures this subscriber's own stack whenever :warn is at or above the
      # deprecated `backtrace_level`. An appender that captures its own backtraces, such as
      # `:sentry_ruby` at :warn, keeps the one the entry already has.
      def log_redirect_warning(event, message:, payload:)
        logger = controller_logger(event)
        return unless logger&.warn?

        controller = event.payload[:request]&.controller_instance
        logger.warn(message:   message,
                    payload:   payload,
                    backtrace: clean_backtrace(event.payload[:stack_trace], controller))
      end

      # Rails logs every CSRF event at :warn, and only while log_warning_on_csrf_failure is on.
      def log_csrf_warning(event, message)
        return unless ::ActionController::Base.log_warning_on_csrf_failure

        logger = controller_logger(event)
        logger&.warn(call_site: call_site(event, logger, :warn, from_stack: false)) do
          payload = event.payload
          {
            message: message,
            payload: {
              controller:     payload[:controller],
              action:         payload[:action],
              sec_fetch_site: payload[:sec_fetch_site],
              message:        payload[:message]
            }.compact
          }
        end
      end

      # The name of a Symbol or String filter, such as "authenticate", as Rails' structured event logs it,
      # or the inspect of any other filter, such as a Proc.
      def filter_name(filter)
        filter.is_a?(Symbol) || filter.is_a?(String) ? filter.to_s : filter.inspect
      end

      def extract_path(path)
        index = path.index("?")
        index ? path[0, index] : path
      end

      def action_message(message, payload)
        if self.class.action_message_format
          self.class.action_message_format.call(message, payload)
        else
          "#{message} ##{payload[:action]}"
        end
      end
    end
  end
end
