module RailsSemanticLogger
  module Metrics
    # Records each query that Active Record sends to its database as `db.client.operation.duration`,
    # OpenTelemetry's stable database client metric, in seconds. It leaves out the queries that never
    # reach the database (served from the query cache) and those that Rails runs to read the schema.
    # Each is summarized by the name that Rails gives it, such as "Article Load" (see QUERY_SUMMARY).
    #
    # Counts each strict loading violation that Active Record reports instead of raising, while
    # `action_on_strict_loading_violation` is :log, as `rails.active_record.strict_loading_violations`,
    # by the model and the association that was lazily loaded: where the N+1 queries are.
    class ActiveRecord < Subscriber
      # The logger of Active Record, whose name is the meter of its metrics.
      def self.logger
        ::ActiveRecord::Base.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[
        db.system.name db.namespace db.query.summary error.type rails.active_record.model
        rails.active_record.association
      ].freeze

      NAME = "db.client.operation.duration".freeze

      # Rails' names for the queries it runs to read the schema or explain a query, as its own log
      # subscriber leaves out.
      IGNORE_NAMES = %w[SCHEMA EXPLAIN].freeze

      # OpenTelemetry's db.system.name for each adapter that Rails ships, by its adapter_name. Any
      # other adapter is named by its adapter_name, in lowercase.
      SYSTEM_NAMES = {
        "PostgreSQL"     => "postgresql",
        "PostGIS"        => "postgresql",
        "Mysql2"         => "mysql",
        "Trilogy"        => "mysql",
        "SQLite"         => "sqlite",
        "SQLServer"      => "microsoft.sql_server",
        "OracleEnhanced" => "oracle.db"
      }.freeze

      # The operations that Rails ends the name of a model's query with, such as "Article Load". Rails
      # names the query that loads the records of eager_load "Eager Load" from 8.1, and "SQL" before, as
      # it always names the one that first finds their ids for a limit. It names that of ids "Ids" until
      # 8.1, and "Pluck" after.
      QUERY_OPERATIONS = [
        "Load", "Eager Load", "Create", "Update", "Update All", "Destroy", "Delete All",
        "Insert", "Bulk Insert", "Upsert", "Bulk Upsert", "Pluck", "Ids", "Exists?",
        "Count", "Sum", "Average", "Minimum", "Maximum"
      ].freeze

      # The query names that Rails gives: "TRANSACTION", or the name of a model and an operation. An
      # application can give a query any other name, which could hold values that change or are
      # sensitive, as could the name of an anonymous model, so those are left out. Only the shape of the
      # name is checked, not whether it names a model.
      QUERY_SUMMARY = /
        \A(?:TRANSACTION|
        [[:upper:]][[:word:]]*(?:::[[:upper:]][[:word:]]*)*[ ](?:#{Regexp.union(QUERY_OPERATIONS).source}))\z
      /x

      def sql(event)
        payload = event.payload
        return if payload[:cached] || IGNORE_NAMES.include?(payload[:name])

        time(NAME, event, dimensions(payload))
      end

      # The model is the class of the record whose association was lazily loaded, and the association
      # its name: both are the application's own, a small, fixed set. A model of an anonymous class is
      # recorded without one.
      def strict_loading_violation(event)
        payload    = event.payload
        dimensions = {"rails.active_record.association" => payload[:reflection].name.to_s}
        model      = payload[:owner]&.name
        dimensions["rails.active_record.model"] = model if model
        increment("rails.active_record.strict_loading_violations", "{violation}", dimensions)
      end

      private

      def dimensions(payload)
        dimensions = {}
        connection = payload[:connection]
        if connection
          dimensions["db.system.name"] = system_name(connection)
          namespace                    = namespace(connection)
          dimensions["db.namespace"]   = namespace if namespace
        end
        summary                        = query_summary(payload[:name])
        dimensions["db.query.summary"] = summary if summary
        failure                  = raised_error_type(payload)
        dimensions["error.type"] = failure if failure
        dimensions
      end

      # MariaDB shares MySQL's adapters, which tell them apart.
      def system_name(connection)
        return "mariadb" if connection.respond_to?(:mariadb?) && connection.mariadb?

        adapter_name = connection.adapter_name
        SYSTEM_NAMES.fetch(adapter_name) { adapter_name.downcase }
      end

      # The database, as the application's database configuration names it. A SQLite database is a
      # file: it is named without its directory, which differs per deployment.
      def namespace(connection)
        database = connection.pool.db_config.database&.to_s
        return database unless database && connection.adapter_name == "SQLite"

        File.basename(database, ".*")
      rescue StandardError
        nil
      end

      # The name that Rails gave the query, or nil when it is not one of Rails' own names. OpenTelemetry's
      # conventions take a summary from instrumentation hooks, such as this one, or from parsing the
      # SQL, which this does not do.
      def query_summary(name)
        name if name.is_a?(String) && name.valid_encoding? && QUERY_SUMMARY.match?(name)
      end
    end
  end
end
