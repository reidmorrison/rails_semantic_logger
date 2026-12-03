require_relative "../test_helper"
require_relative "../mongo_command_events"

module Metrics
  class MongoTest < Minitest::Test
    describe RailsSemanticLogger::Metrics::Mongo do
      include MongoCommandEvents

      let(:recorder) { RailsSemanticLogger::Metrics::Mongo.new }

      def db_metrics(&block)
        semantic_logger_metrics(&block).select { |metric| metric.name == "db.client.operation.duration" }
      end

      it "records through the driver's logger, whose name is the meter" do
        assert_same Mongo::Logger.logger, RailsSemanticLogger::Metrics::Mongo.logger
        assert_equal "Mongo", RailsSemanticLogger::Metrics::Mongo.logger.name
      end

      it "is subscribed for every client" do
        subscribers = Mongo::Monitoring::Global.subscribers[Mongo::Monitoring::COMMAND]

        assert_equal(1, subscribers.count { |s| s.is_a?(RailsSemanticLogger::Metrics::Mongo) })
      end

      it "records a command with the system, database, operation and summary, and never the collection" do
        metrics = db_metrics { recorder.succeeded(succeeded_event(find_command, duration: 0.25)) }

        assert_equal 1, metrics.size
        metric = assert_metric(metrics, name: "db.client.operation.duration", kind: :histogram, unit: "s")

        assert_equal(
          {
            "db.system.name"    => "mongodb",
            "db.namespace"      => "blog",
            "db.operation.name" => "find",
            "db.query.summary"  => "find"
          },
          metric.dimensions
        )
        assert_in_delta 0.25, metric.value
      end

      it "records nothing when a command starts" do
        assert_empty(db_metrics { recorder.started(started_event(command_payload(find_command))) })
      end

      it "records a failure that the server reported by the name of its error code" do
        failure = BSON::Document.new("ok" => 0, "code" => 13, "codeName" => "Unauthorized")
        metrics = db_metrics { recorder.failed(failed_event(find_command, message: "denied", failure: failure)) }

        assert_equal "Unauthorized",
                     assert_metric(metrics, name: "db.client.operation.duration").dimensions["error.type"]
      end

      it "records a failure without a code name by its code" do
        failure = BSON::Document.new("ok" => 0, "code" => 13)
        metrics = db_metrics { recorder.failed(failed_event(find_command, message: "denied", failure: failure)) }

        assert_equal "13", assert_metric(metrics, name: "db.client.operation.duration").dimensions["error.type"]
      end

      it "records a failure before the server replied as _OTHER" do
        metrics = db_metrics { recorder.failed(failed_event(find_command, message: "Connection reset")) }

        assert_equal "_OTHER", assert_metric(metrics, name: "db.client.operation.duration").dimensions["error.type"]
      end

      it "reports a failure to read the failure of a command, without failing the command" do
        internal = SemanticLogger::Test::CaptureLogEvents.new
        event    = failed_event(find_command, message: "denied")
        event.define_singleton_method(:failure) { raise NoMethodError, "failure" }

        SemanticLogger.stub(:internal_logger, internal) { db_metrics { recorder.failed(event) } }

        assert_equal 1, internal.events.size
        assert_includes internal.events[0].message, "failed to record a metric"
      end

      it "records nothing while no metric appender collects the metrics" do
        metrics = Mongo::Logger.logger.stub(:collecting_metrics?, false) do
          db_metrics { recorder.succeeded(succeeded_event(find_command)) }
        end

        assert_empty metrics
      end

      it "reports a failure to record once, without failing the command" do
        internal = SemanticLogger::Test::CaptureLogEvents.new

        SemanticLogger.stub(:internal_logger, internal) do
          Mongo::Logger.logger.stub(:collecting_metrics?, -> { raise "broken" }) do
            recorder.succeeded(succeeded_event(find_command))
            recorder.succeeded(succeeded_event(find_command))
          end
        end

        assert_equal 1, internal.events.size
        assert_includes internal.events[0].message, "failed to record a metric"
      end

      it "records the commands of a client created once the application has initialized" do
        client  = Mongo::Client.new(["db.example.com:27017"], database: "blog", server_selection_timeout: 0.1,
                                                              monitoring_io: false)
        metrics = db_metrics { client.monitoring.succeeded(Mongo::Monitoring::COMMAND, succeeded_event(find_command)) }

        assert_equal 1, metrics.size
      ensure
        client&.close
      end

      # Its log entries are the driver's text in its own logger, but its time in the database counts.
      it "records the commands of a client given a logger of its own" do
        client  = Mongo::Client.new(["db.example.com:27017"], database: "blog", server_selection_timeout: 0.1,
                                                              monitoring_io: false,
                                                              logger: SemanticLogger::Logger.new("OwnMongo", :info))
        metrics = db_metrics { client.monitoring.succeeded(Mongo::Monitoring::COMMAND, succeeded_event(find_command)) }

        assert_equal 1, metrics.size
      ensure
        client&.close
      end
    end
  end
end
