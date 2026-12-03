# This subscriber replaces the text that the MongoDB Ruby driver logs for each command, through its
# Mongo::Monitoring::CommandLogSubscriber, with one structured entry per command. When the driver
# changes what it logs, bring the change across here. Compare against the driver's subscriber:
#
#   https://github.com/mongodb/mongo-ruby-driver/blob/master/lib/mongo/monitoring/command_log_subscriber.rb
#
# The driver logs, at :debug, a "STARTED" line with the server, the request id, the connection, the
# database, the command's name and the command itself (truncated to 250 characters unless the client
# sets `truncate_logs: false`), then a "SUCCEEDED" line with its duration, or a "FAILED" line with the
# failure's message and its duration. This subscriber logs the same facts once, as the command
# completes, at :debug, as Active Record logs each query, with each value in the payload, the
# duration in the entry's `duration:`, and a message that names only the command: "find", or
# "find failed".
#
# It needs the driver's started_event on the completed events, from mongo 2.15 (Mongoid 8 and 9
# require 2.18 or later).
module RailsSemanticLogger
  module Mongo
    # A subscriber of the driver's command monitoring (the Mongo::Monitoring::CommandSubscriber
    # interface: #started, #succeeded and #failed), subscribed for every client through
    # Mongo::Monitoring::Global.
    class CommandSubscriber
      # The keys of the command that the driver adds to every command, which say nothing about it:
      # the database, which the entry names, the session, and the cluster time and its signature.
      IGNORED_COMMAND_KEYS = %w[$db lsid $clusterTime].freeze

      # Subscribes a new instance to the commands of every client created from now on: the driver
      # gives a client the global subscribers when it creates the client.
      def self.attach
        ::Mongo::Monitoring::Global.subscribe(::Mongo::Monitoring::COMMAND, new)
      end

      # Nothing is logged until the command completes, when its started event is known too.
      def started(_event)
      end

      def succeeded(event)
        log(event, event.command_name)
      end

      def failed(event)
        log(event, "#{event.command_name} failed", failure: event.message)
      end

      private

      # The driver calls its subscribers in the code that sends the command, so a subscriber that
      # raises fails the command. A failure to log is reported once instead.
      def log(event, message, **failure)
        return unless logger.debug?

        logger.debug(message: message, payload: payload(event).merge!(failure), duration: event.duration * 1000)
      rescue StandardError => e
        report(e)
      end

      # The logger of the driver, which the engine replaced, read on each command.
      def logger
        ::Mongo::Logger.logger
      end

      def payload(event)
        started    = event.started_event
        command    = started.command
        collection = collection(command)

        payload                = {database: event.database_name}
        payload[:collection]   = collection if collection
        payload[:command_name] = event.command_name
        # The driver gives the started event of a sensitive command, such as an authentication, an
        # empty command.
        payload[:command]      = command.except(*IGNORED_COMMAND_KEYS) unless command.empty?
        payload[:server]       = event.address.to_s
        payload[:request_id]   = event.request_id
        payload[:operation_id] = event.operation_id
        connection(payload, started)
        payload
      end

      # The connection's generation and id in the client's pool, and the server's id for it, as the
      # driver logs them, when known.
      def connection(payload, started)
        payload[:connection_generation] = started.connection_generation if started.connection_generation
        payload[:connection_id]         = started.connection_id if started.connection_id
        payload[:server_connection_id]  = started.server_connection_id if started.server_connection_id
      end

      # The collection that the command is about: the value of its first key, such as
      # `{"find" => "articles"}`, or of its "collection" key, for a getMore. A command about the database,
      # such as `{"listCollections" => 1}`, has none.
      def collection(command)
        collection = command["collection"] || command.values.first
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
    end
  end
end
