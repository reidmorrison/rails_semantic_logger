module RailsSemanticLogger
  module Metrics
    # Records the metrics of Action Cable. No OpenTelemetry convention covers WebSocket channels, so
    # they are named under `rails.action_cable`.
    class ActionCable < Subscriber
      # The logger of Action Cable, whose name is the meter of its metrics.
      def self.logger
        ::ActionCable::Server::Base.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[code.function.name error.type].freeze

      # How long a channel took to perform an action that a client asked for, by its channel and
      # action, such as "ChatChannel#speak": a fixed set, as Action Cable performs only the public
      # methods that the application's channels define. A channel with no name is recorded without one.
      def perform_action(event)
        payload    = event.payload
        dimensions = {}
        if payload[:channel_class] && payload[:action]
          dimensions["code.function.name"] = "#{payload[:channel_class]}##{payload[:action]}"
        end
        error = raised_error_type(payload)
        dimensions["error.type"] = error if error
        time("rails.action_cable.perform_action.duration", event, dimensions)
      end

      # Counts the messages broadcast. Not by broadcasting, whose names are made by the application,
      # often from a record's id, so they are not a fixed set.
      def broadcast(event)
        dimensions = {}
        error      = raised_error_type(event.payload)
        dimensions["error.type"] = error if error
        increment("rails.action_cable.broadcasts", "{broadcast}", dimensions)
      end
    end
  end
end
