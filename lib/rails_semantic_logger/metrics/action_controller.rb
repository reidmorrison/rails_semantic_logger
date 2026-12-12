module RailsSemanticLogger
  module Metrics
    # Records the metrics of Action Controller, from the events that Rails instruments for its own log
    # subscriber: when Rails adds or changes one, follow it here too. See the upstream source links at
    # the top of lib/rails_semantic_logger/action_controller/log_subscriber.rb.
    #
    # No OpenTelemetry convention covers them (the request itself is http.server.request.duration,
    # see RailsSemanticLogger::Rack::Metrics), so they are named under `rails.action_controller`.
    class ActionController < Subscriber
      # The logger of Action Controller, whose name is the meter of its metrics.
      def self.logger
        ::ActionController::Base.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[
        code.function.name http.response.status_code error.type rails.action_controller.filter
        rails.action_controller.redirect.kind rails.action_controller.csrf.reason rails.cache.operation.name
      ].freeze

      # How long the controller took to process the action, without the middleware, and how many queries
      # it sent to the database (see #record_queries).
      def process_action(event)
        payload    = event.payload
        dimensions = {}
        # An anonymous controller has no name, so it is recorded without one, as an anonymous mailer is.
        dimensions["code.function.name"]        = "#{payload[:controller]}##{payload[:action]}" if payload[:controller]
        dimensions["http.response.status_code"] = payload[:status] if payload[:status]
        failure                                 = raised_error_type(payload)
        dimensions["error.type"]                = failure if failure
        time("rails.action_controller.process_action.duration", event, dimensions)
        record_queries(payload, dimensions.slice("code.function.name"))
      end

      def halted_callback(event)
        increment("rails.action_controller.halted_callbacks", "{callback}",
                  "rails.action_controller.filter" => filter(event.payload[:filter]))
      end

      # Rails 8.1+.
      def rescue_from_callback(event)
        increment("rails.action_controller.rescued_exceptions", "{exception}",
                  "error.type" => error_type(event.payload[:exception]))
      end

      def redirect_to(event)
        payload    = event.payload
        dimensions = {}
        dimensions["http.response.status_code"] = payload[:status] if payload[:status]
        function = function(payload[:request])
        dimensions["code.function.name"] = function if function
        increment("rails.action_controller.redirects", "{redirect}", dimensions)
      end

      # Rails 8.1+, with action_on_open_redirect = :notify.
      def open_redirect(_event)
        increment("rails.action_controller.unsafe_redirects", "{redirect}",
                  "rails.action_controller.redirect.kind" => "open")
      end

      # Rails 8.1+, with action_on_path_relative_redirect = :notify.
      def unsafe_redirect(_event)
        increment("rails.action_controller.unsafe_redirects", "{redirect}",
                  "rails.action_controller.redirect.kind" => "path_relative")
      end

      def send_file(event)
        time("rails.action_controller.send_file.duration", event)
      end

      def send_data(event)
        time("rails.action_controller.send_data.duration", event)
      end

      # Rails 8.2+, which reports these through events instead of logging them.
      def csrf_token_fallback(_event)
        csrf("token_fallback")
      end

      def csrf_request_blocked(_event)
        csrf("request_blocked")
      end

      def csrf_javascript_blocked(_event)
        csrf("javascript_blocked")
      end

      # Rails instruments the fragment cache whenever caching is on; only its log subscriber checks
      # enable_fragment_cache_logging, so these are recorded either way.
      %w[write_fragment read_fragment exist_fragment? expire_fragment expire_page write_page].each do |operation|
        define_method(operation) do |event|
          time(
            "rails.action_controller.fragment_cache.duration",
            event,
            "rails.cache.operation.name" => operation.delete_suffix("?")
          )
        end
      end

      private

      def csrf(reason)
        increment("rails.action_controller.csrf_events", "{event}", "rails.action_controller.csrf.reason" => reason)
      end

      # A callback named by a method keeps its name; any other, such as a block, is named by its class
      # (see #class_name), so that the number of series stays bounded.
      def filter(filter)
        filter.is_a?(Symbol) || filter.is_a?(String) ? filter.to_s : class_name(filter.class)
      end

      # "ArticlesController#show": the controller and action handling the request, when known. An
      # anonymous controller has no name, so there is none.
      def function(request)
        controller = request&.controller_instance
        name       = controller&.class&.name
        return unless name

        "#{name}##{controller.action_name}"
      end

      # Records how many queries the action sent to the database, from the counts that Active Record
      # adds to the event's payload on Rails 7.2+, in the histogram
      # `rails.action_controller.process_action.queries`, by the action (`code.function.name`). Rails counts
      # every query but its schema and transaction statements, until the action returns, so the
      # queries of a body streamed after it are not counted. Those served from the query cache never
      # reach the database, so they are left out. A high count for an action is the sign of an N+1
      # query. Nothing is recorded without Active Record.
      def record_queries(payload, dimensions)
        count = payload[:queries_count]
        return unless count.is_a?(Integer)

        record_value("rails.action_controller.process_action.queries", count - payload[:cached_queries_count].to_i,
                     "{query}", dimensions)
      end
    end
  end
end
