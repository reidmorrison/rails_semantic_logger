require "active_support/core_ext/string/filters"
require "active_support/json"
require "active_support/parameter_filter"

module RailsSemanticLogger
  module ActionCable
    # Knows how the data that Action Cable sends and receives is logged. It is filtered first, by
    # Action Cable's `filter_parameters` (the application's `config.filter_parameters`), as Rails
    # filters the arguments of an action that it logs, so that no secret reaches what is logged. Then,
    # as Rails logs at most 300 characters of a message's `inspect`, it is logged as structured data
    # under its key only when it is a small Hash: one that holds only Hashes, Arrays, Strings,
    # Symbols, numbers, true, false and nil, and whose `inspect` is at most 300 characters. Any other
    # data (an Array, a String, a number or any other value alone, or a large or other Hash) is logged
    # as text under "<key>_text": a String as it is, any other the filtered data's `inspect`, cut short
    # at 300 characters, with the length of the whole text under "<key>_length", so that an entry is
    # bounded as Rails' text was. A String alone, such as the HTML of a Turbo Stream, cannot be
    # filtered: only its first 300 characters are logged. So a key always holds values of one type (a
    # Hash under "<key>", a String under "<key>_text", an Integer under "<key>_length"), whatever the
    # data. A subscription's identifier, and the command that a client sent, are bounded the same way,
    # as are the names that a client sends: the channel that it subscribes to, and the action that it
    # asks for.
    #
    # Each caller gives its own Action Cable configuration (see .filter), so that this module holds
    # no configuration of its own: it only keeps the filter that it last built, for as long as the
    # configuration's filter parameters stay the same.
    module LoggedData
      # The most characters that are logged of a String, or of the `inspect` of other data, as Rails
      # logs at most 300 characters of a message.
      MAX_LENGTH = 300

      # The classes of the values that data logged as a structure may hold.
      PLAIN_CLASSES = [String, Symbol, Numeric, TrueClass, FalseClass, NilClass].freeze

      # Returns [ActiveSupport::ParameterFilter] the filter of an Action Cable configuration, such as
      # `ActionCable.server.config`. It is built once for each set of filter parameters, and built again
      # when the configuration's filter parameters change, even a String among them changed in place.
      def self.filter(config)
        parameters = config.filter_parameters
        cached     = @filter
        return cached.last if cached && cached.first == parameters

        filter  = ActiveSupport::ParameterFilter.new(parameters)
        @filter = [frozen_copy(parameters), filter].freeze
        filter
      end

      # Forgets the filter that .filter last built. Meant for tests, so that each starts without one.
      def self.reset_filter
        @filter = nil
      end

      # Returns [Hash] the payload fields that log the data, such as the arguments of an action, or a
      # message that a channel transmits or that is broadcast: the data, filtered, under the given key
      # when it is a small Hash, otherwise as text cut short at MAX_LENGTH characters under
      # "<key>_text", with the length of the whole text under "<key>_length". Empty when there is no
      # data.
      def self.payload(key, data, filter)
        return {} if data.nil?

        filtered_payload(key, filtered(data, filter))
      end

      # Returns [Hash] the payload fields that log the identifier of a subscription, the JSON that
      # names its channel and its parameters: decoded and filtered, under "subscription_identifier"
      # when it is small, otherwise as text under "subscription_identifier_text" with its length (see
      # .payload). When it is not the JSON of a Hash, which cannot be filtered,
      # "subscription_identifier_text" is "[FILTERED]", without a length, which would tell how long a
      # secret is. Empty when there is none. Not named "identifier", which Action View logs as a
      # String (the template's path), so that a store that maps the fields of every entry to one type
      # each accepts both.
      def self.subscription_identifier_payload(identifier, filter)
        return {} if identifier.nil?

        decoded = decode(identifier)
        return filtered_payload(:subscription_identifier, filter.filter(decoded)) if decoded.is_a?(Hash)

        {subscription_identifier_text: ActiveSupport::ParameterFilter::FILTERED}
      end

      # Returns [Hash] the command that a client sent and the identifier of the subscription it names,
      # without its data, as the payload of an entry about the command. The command's name, such as
      # "subscribe", is logged under "command_name" only when it is a String of at most MAX_LENGTH
      # characters, otherwise as text under "command_name_text", with the length of the whole text
      # under "command_name_length" (see .payload), and the identifier as
      # .subscription_identifier_payload logs it. Not named "command", which the MongoDB command log
      # logs as a Hash (the whole command), so that a store that maps the fields of every entry to one
      # type each accepts both. Empty when the command is not a Hash, so that logging it cannot raise.
      def self.command(command, filter)
        return {} unless command.is_a?(Hash)

        {
          **command_payload(command["command"], filter),
          **subscription_identifier_payload(command["identifier"], filter)
        }
      end

      # The fields of the name of a command: a short String as it is, any other as text.
      def self.command_payload(name, filter)
        return {} if name.nil?
        return {command_name: name} if name.is_a?(String) && name.length <= MAX_LENGTH

        text_payload(:command_name, text(filtered(name, filter)))
      end

      # Returns [Hash] the payload fields that log a name that a client sent, such as the channel that
      # it subscribes to, or the action that it asks a channel for: under the given key while it is a
      # String or Symbol of at most MAX_LENGTH characters, as Action Cable names a channel or an action,
      # otherwise as text cut short at MAX_LENGTH characters under "<key>_text", with the length of the
      # whole text under "<key>_length" (see .payload), so that a client cannot make an entry as large
      # as what it sends. Any other value is not a name that Action Cable would accept (it raises on one
      # first), so nothing of it is logged: only "<key>_text" `[FILTERED]`, without a length, as a
      # subscription's identifier that is not the JSON of a Hash is.
      # Empty when there is none.
      def self.name_payload(key, name)
        return {} if name.nil?
        return {"#{key}_text": ActiveSupport::ParameterFilter::FILTERED} unless name.is_a?(String) || name.is_a?(Symbol)
        return {key => name} if name.length <= MAX_LENGTH

        text_payload(key, name.to_s)
      end

      # The fields of data that is already filtered: a Hash when it is small and plain, otherwise text.
      def self.filtered_payload(key, filtered)
        text = text(filtered)
        return {key => filtered} if filtered.is_a?(Hash) && text.length <= MAX_LENGTH && plain?(filtered)

        text_payload(key, text)
      end

      # The fields of text: its first MAX_LENGTH characters, and its whole length.
      def self.text_payload(key, text)
        {"#{key}_text": text.truncate(MAX_LENGTH), "#{key}_length": text.length}
      end

      # The text of data that is already filtered: a String as it is, any other data its `inspect`.
      def self.text(filtered)
        filtered.is_a?(String) ? filtered : filtered.inspect
      end

      # The decoded JSON, or nil when it is not JSON.
      def self.decode(json)
        ActiveSupport::JSON.decode(json)
      rescue StandardError
        nil
      end

      # Returns the data with each Hash in it filtered, however deep in Arrays it is: the filter itself
      # filters what a Hash holds.
      def self.filtered(data, filter)
        case data
        when Hash
          filter.filter(data)
        when Array
          data.map { |value| filtered(value, filter) }
        else
          data
        end
      end

      # A copy of the filter parameters that no one can change, not even a String in it changed in
      # place, to compare the configuration's parameters with.
      def self.frozen_copy(parameters)
        parameters.map { |parameter| parameter.frozen? ? parameter : parameter.dup.freeze }.freeze
      end

      # Whether the data holds only Hashes, Arrays and PLAIN_CLASSES, its keys included. Asked only of
      # data whose `inspect` is short, so that it walks little.
      def self.plain?(data)
        case data
        when Hash
          data.all? { |key, value| plain?(key) && plain?(value) }
        when Array
          data.all? { |value| plain?(value) }
        else
          PLAIN_CLASSES.any? { |klass| data.is_a?(klass) }
        end
      end
      private_class_method :command_payload, :filtered_payload, :text_payload, :text, :decode, :filtered,
                           :frozen_copy, :plain?
    end
  end
end
