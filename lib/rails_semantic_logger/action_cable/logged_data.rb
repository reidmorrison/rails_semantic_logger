require "active_support/json"
require "active_support/parameter_filter"

module RailsSemanticLogger
  module ActionCable
    # Knows how the data that Action Cable sends and receives is logged: as a Hash in the payload,
    # filtered by Action Cable's `filter_parameters` (the application's `config.filter_parameters`), as
    # Rails filters the arguments of an action that it logs, never as text cut short at 300 characters,
    # which can still hold a secret.
    #
    # Each caller gives the filter of its own Action Cable configuration (see .filter), so that this
    # module holds no configuration of its own.
    module LoggedData
      # Returns [ActiveSupport::ParameterFilter] the filter of an Action Cable configuration, such as
      # `ActionCable.server.config`.
      def self.filter(config)
        ActiveSupport::ParameterFilter.new(config.filter_parameters)
      end

      # Returns the data filtered when it is a Hash, such as the arguments of an action, or a message
      # that a channel transmits; any other value as it is.
      def self.data(data, filter)
        data.is_a?(Hash) ? filter.filter(data) : data
      end

      # Returns [Hash] the identifier of a subscription, the JSON that names its channel and its
      # parameters, decoded and filtered; "[FILTERED]" when it is not the JSON of a Hash, as it cannot
      # be filtered; or nil when there is none.
      def self.identifier(identifier, filter)
        return if identifier.nil?

        decoded = ActiveSupport::JSON.decode(identifier)
        decoded.is_a?(Hash) ? filter.filter(decoded) : ActiveSupport::ParameterFilter::FILTERED
      rescue StandardError
        ActiveSupport::ParameterFilter::FILTERED
      end

      # Returns [Hash] the command that a client sent and the identifier of the subscription it names,
      # without its data, as the payload of an entry about the command. Empty when the command is not a
      # Hash, so that logging it cannot raise.
      def self.command(command, filter)
        return {} unless command.is_a?(Hash)

        {command: command["command"], identifier: identifier(command["identifier"], filter)}.compact
      end
    end
  end
end
