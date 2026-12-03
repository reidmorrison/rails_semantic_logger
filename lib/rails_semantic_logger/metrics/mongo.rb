module RailsSemanticLogger
  module Metrics
    # Records each command that the MongoDB Ruby driver sends as `db.client.operation.duration`,
    # OpenTelemetry's stable database client metric, in seconds, as Metrics::ActiveRecord records each
    # query, with the same dimensions: `db.system.name` (`mongodb`), `db.namespace` (the database),
    # `db.query.summary`, and `error.type` when the command failed. It also has `db.operation.name`,
    # the command's name, as OpenTelemetry's MongoDB conventions name it.
    #
    # The summary is the command's name too, such as "find", so that the Database dashboard, which
    # groups the queries by their summary, shows each command. It is never the collection, which,
    # unlike the model in Active Record's summary, an application can name from its data, such as one
    # collection for each tenant or month.
    #
    # A subscriber of the driver's command monitoring (the Mongo::Monitoring::CommandSubscriber
    # interface), subscribed for every client through Mongo::Monitoring::Global, rather than an
    # ActiveSupport::Notifications subscriber, as the driver instruments nothing through it.
    class Mongo
      # The logger of the driver, whose name is the meter of its metrics.
      def self.logger
        ::Mongo::Logger.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[db.system.name db.namespace db.operation.name db.query.summary error.type].freeze

      NAME = "db.client.operation.duration".freeze

      # Subscribes a new instance to the commands of every client created from now on: the driver
      # gives a client the global subscribers when it creates the client.
      def self.attach
        ::Mongo::Monitoring::Global.subscribe(::Mongo::Monitoring::COMMAND, new)
      end

      # Nothing is recorded until the command completes, with its duration.
      def started(_event)
      end

      def succeeded(event)
        record(event)
      end

      # The error.type of a command that the server refused is the name of its error code, such as
      # "DuplicateKey", or else its number. One that failed before the server replied, such as on a
      # network error, has neither: the driver gives the subscribers the message of its exception
      # only, not its class.
      def failed(event)
        failure = event.failure || {}
        record(event, failure["codeName"] || failure["code"]&.to_s || "_OTHER")
      end

      private

      # The driver calls its subscribers in the code that sends the command, so a subscriber that
      # raises fails the command. A metric that fails is reported once instead.
      def record(event, error_type = nil)
        logger = self.class.logger
        return unless logger.collecting_metrics?

        dimensions = {
          "db.system.name"    => "mongodb",
          "db.namespace"      => event.database_name,
          "db.operation.name" => event.command_name,
          "db.query.summary"  => event.command_name
        }
        dimensions["error.type"] = error_type if error_type
        logger.time(NAME, duration: event.duration * 1000, dimensions: dimensions)
      rescue StandardError => e
        report(e)
      end

      def report(exception)
        return if @reported

        @reported = true
        SemanticLogger.internal_logger.warn(
          "#{self.class.name} failed to record a metric. Further failures are not reported.", exception
        )
      rescue StandardError
        nil
      end
    end
  end
end
