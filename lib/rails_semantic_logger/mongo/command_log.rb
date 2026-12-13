# Logs the commands of the MongoDB Ruby driver as structured entries, in place of the text that its
# Mongo::Monitoring::CommandLogSubscriber logs. When the driver changes what it logs, bring the change
# across here. Compare against the driver's subscriber:
#
#   https://github.com/mongodb/mongo-ruby-driver/blob/master/lib/mongo/monitoring/command_log_subscriber.rb
#
# The driver logs, at :debug, a "STARTED" line with the server, the request id, the connection, the
# database, the command's name and the command itself (truncated to 250 characters unless the client
# sets `truncate_logs: false`), then a "SUCCEEDED" line with its duration, or a "FAILED" line with the
# failure's message and its duration. This logs the same facts once, as the command completes, at
# :debug, as Active Record logs each query, with each value in the payload, the duration in the
# entry's `duration:`, and a message that names only the command: "find", or "find failed".
#
# The command stays a Hash rather than the driver's truncated text. While the client truncates its
# logs, as by default, each String in it is cut at the driver's 250 characters, and each Array at its
# first 100 elements, such as a filter's `$in` of many ids. The number of the elements left out of all
# the command's Arrays is logged as `omitted_elements_count`, rather than as a marker in each Array: a
# String in an Array of numbers would give it two types, which a store that maps fields dynamically,
# such as Elasticsearch, rejects. A Hash keeps all its keys, as a command whose filter or document has
# thousands of fields is rare, and each value in it is cut.
#
# The command's BSON numbers, such as the cursor id of a getMore, are logged as the Integer that they
# hold, and a BSON timestamp, such as the `afterClusterTime` of a causally consistent read, as its
# seconds and increment, `{"t" => seconds, "i" => increment}`, as its extended JSON names them: a
# formatter that writes any other object as its text, such as the OTLP one, would write their address.
#
# The driver gives every client a CommandLogSubscriber of its own, and offers no switch for it alone
# (`monitoring: false` turns off every subscriber of the client). So, rather than subscribing for
# every client, which would also log the commands of a client given a logger of its own, such as the
# one that Semantic Logger's MongoDB appender writes its entries with (each insert of an entry would
# then be logged as another entry, forever), extensions/mongo/command_log_subscriber.rb asks this to
# log in place of the driver's subscriber, only for a client that logs through the driver's logger,
# Mongo::Logger.logger. That covers the clients created before the engine replaced that logger too,
# as the driver's subscriber reads it on each command.
#
# It needs the driver's started_event on the completed events, from mongo 2.15 (Mongoid 8 and 9
# require 2.18 or later). With an older driver, the driver's text is left alone.
module RailsSemanticLogger
  module Mongo
    class CommandLog
      # The keys that the driver adds to commands, which say nothing about the command: the database,
      # which the entry names, the session, the number of a transaction or a retryable write in that
      # session, and the cluster time and its signature, as the driver lists them
      # (Mongo::Protocol::Msg::INTERNAL_KEYS).
      IGNORED_COMMAND_KEYS = %w[$db lsid txnNumber $clusterTime signature].freeze

      # The lists of documents of the write commands, which can be as large as the server accepts.
      # Each is logged as the number of its documents, as `documents_count`, `updates_count` or
      # `deletes_count`, rather than in the command, which keeps its shape: its filter, sort, pipeline,
      # projection and options.
      BULK_KEYS = %w[documents updates deletes].freeze

      # While truncating: the characters kept of a String, as the driver keeps of its text
      # (Mongo::Monitoring::CommandLogSubscriber::LOG_STRING_LIMIT), and the elements kept of an Array.
      STRING_LIMIT = 250
      ARRAY_LIMIT  = 100

      # The commands whose own key names the collection that they are about, such as
      # `{"find" => "articles"}`. The first key of any other command names something else, such as the
      # user of a `{"dropUser" => "alice"}`. A getMore names its collection with its "collection" key.
      COLLECTION_COMMANDS = %w[
        aggregate collMod collStats compact convertToCapped count create createIndexes
        createSearchIndexes delete distinct drop dropIndexes dropSearchIndex find findAndModify insert
        killCursors listIndexes mapReduce reIndex update updateSearchIndex validate
      ].freeze

      # Whether the driver gives the completed events their started event, which the entry reads its
      # command and connection from.
      def self.supported?
        ::Mongo::Monitoring::Event::CommandSucceeded.method_defined?(:started_event)
      end

      # Logs the commands of every client that logs through Mongo::Logger.logger as structured entries,
      # in place of the driver's text, when the driver supports it.
      def self.attach
        return unless supported?

        require "rails_semantic_logger/extensions/mongo/command_log_subscriber"
        ::Mongo::Monitoring::CommandLogSubscriber.prepend(RailsSemanticLogger::Extensions::Mongo::CommandLogSubscriber)
      end

      class << self
        # Returns [CommandLog] the one instance that logs for every client, made as the class loads,
        # so that two threads that log their first command at once share it.
        attr_reader :instance
      end

      # truncate: whether the client truncates its logs, which its own log subscriber answers.
      def succeeded(logger, event, truncate: true)
        log(logger, event, event.command_name, truncate)
      end

      def failed(logger, event, truncate: true)
        log(logger, event, "#{event.command_name} failed", truncate, failure: event.message)
      end

      private

      # The driver calls its subscribers in the code that sends the command, so a subscriber that
      # raises fails the command. A failure to log is reported once instead.
      def log(logger, event, message, truncate, **failure)
        return unless logger.debug?

        logger.debug(message: message, payload: payload(event, truncate).merge!(failure),
                     duration: event.duration * 1000)
      rescue StandardError => e
        report(e)
      end

      def payload(event, truncate)
        started    = event.started_event
        command    = started.command
        collection = collection(event.command_name, command)

        payload                = {database: event.database_name}
        payload[:collection]   = collection if collection
        payload[:command_name] = event.command_name
        # The driver gives the started event of a sensitive command, such as an authentication, an
        # empty command.
        add_command(payload, command, truncate) unless command.empty?
        payload[:server]             = event.address.to_s
        # The driver's id of the command's message, which its text names `req`: not "request_id", which
        # the entries of a request have as a String named tag, and which Semantic Logger's OpenTelemetry
        # formatter writes in the same map of attributes as the payload, which would take its place.
        payload[:command_request_id] = event.request_id
        payload[:operation_id]       = event.operation_id
        connection(payload, started)
        payload
      end

      # The command, without the keys that the driver adds to commands, with the number of documents of
      # a write in place of its documents, and the number of the elements left out of its Arrays, if any.
      def add_command(payload, command, truncate)
        values = Values.new(truncate)
        counts = {}
        shown  = {}
        command.each_pair do |key, value|
          next if IGNORED_COMMAND_KEYS.include?(key)

          if BULK_KEYS.include?(key) && value.is_a?(Array)
            counts[:"#{key}_count"] = value.size
          else
            shown[key] = values.bounded(value)
          end
        end
        payload[:command] = shown
        payload.merge!(counts)
        payload[:omitted_elements_count] = values.omitted_elements if values.omitted_elements.positive?
      end

      # The connection's generation and id in the client's pool, and the server's id for it, as the
      # driver logs them, when known.
      def connection(payload, started)
        payload[:connection_generation] = started.connection_generation if started.connection_generation
        payload[:connection_id]         = started.connection_id if started.connection_id
        payload[:server_connection_id]  = started.server_connection_id if started.server_connection_id
      end

      # The collection that the command is about, for a command about a collection. A command about the
      # database, such as `{"listCollections" => 1}`, or about anything else, such as a user, has none.
      def collection(command_name, command)
        collection =
          if command_name == "getMore"
            command["collection"]
          elsif COLLECTION_COMMANDS.include?(command_name)
            command[command_name]
          end
        collection if collection.is_a?(String)
      end

      def report(exception)
        return if @reported

        @reported = true
        SemanticLogger.internal_logger.warn(
          "#{self.class.name} failed to log a MongoDB command. Further failures are not reported.", exception
        )
      rescue StandardError
        nil
      end

      # The values of one command, as they are logged, which counts the elements that it leaves out of
      # the Arrays that it cuts short.
      class Values
        # Returns [Integer] the number of the elements left out of the Arrays cut short so far.
        attr_reader :omitted_elements

        # truncate: whether to cut each String and Array short, as the client truncates its logs.
        def initialize(truncate)
          @truncate         = truncate
          @omitted_elements = 0
        end

        # Returns the value, with each binary value in it replaced by its size, such as the data of a
        # file that GridFS stores in chunks of 255 KiB, each BSON number by its Integer, each BSON
        # timestamp by its seconds and increment, and, while truncating, each String and Array cut short.
        def bounded(value)
          case value
          when BSON::Binary
            "<binary #{value.data.bytesize} bytes>"
          when BSON::Int32, BSON::Int64
            value.value
          when BSON::Timestamp
            {"t" => value.seconds, "i" => value.increment}
          when String
            @truncate && value.length > STRING_LIMIT ? "#{value[0, STRING_LIMIT]}..." : value
          when Hash
            value.to_h { |key, item| [key, bounded(item)] }
          when Array
            bounded_array(value)
          else
            value
          end
        end

        private

        # While truncating, the first ARRAY_LIMIT elements of an Array, with nothing in place of the
        # others, so that every element keeps the type of the others: they are counted instead.
        def bounded_array(array)
          if @truncate && array.size > ARRAY_LIMIT
            @omitted_elements += array.size - ARRAY_LIMIT
            array = array.first(ARRAY_LIMIT)
          end
          array.map { |item| bounded(item) }
        end
      end
      private_constant :Values

      @instance = new
    end
  end
end
