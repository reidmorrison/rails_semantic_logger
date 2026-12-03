require_relative "test_helper"

require_relative "mongo_command_events"

class MongoTest < Minitest::Test
  # Keeps the payloads of the driver's entries, as the appenders receive them.
  class PayloadAppender < SemanticLogger::Subscriber
    def payloads
      @payloads ||= []
    end

    def log(log)
      payloads << log.payload if log.name == "Mongo"
    end
  end

  describe RailsSemanticLogger::Mongo::CommandSubscriber do
    include MongoCommandEvents

    let(:subscriber) { RailsSemanticLogger::Mongo::CommandSubscriber.new }

    it "is subscribed for every client" do
      subscribers = Mongo::Monitoring::Global.subscribers[Mongo::Monitoring::COMMAND]

      assert_equal(1, subscribers.count { |s| s.is_a?(RailsSemanticLogger::Mongo::CommandSubscriber) })
    end

    it "logs nothing when a command starts" do
      messages = semantic_logger_events { subscriber.started(started_event(command_payload(find_command))) }

      assert_empty messages
    end

    it "logs a command that succeeded, with its values in the payload" do
      messages = semantic_logger_events { subscriber.succeeded(succeeded_event(find_command)) }

      assert_equal 1, messages.size, messages
      assert_semantic_logger_event(
        messages[0],
        level:    :debug,
        name:     "Mongo",
        message:  "find",
        duration: 12.5,
        payload:  {
          database:              "blog",
          collection:            "articles",
          command_name:          "find",
          command:               {"find" => "articles", "filter" => {"title" => "Hello"}, "limit" => 1},
          server:                "db.example.com:27017",
          request_id:            7,
          operation_id:          11,
          connection_generation: 1,
          connection_id:         3,
          server_connection_id:  42
        }
      )
      assert_nil messages[0].metric
    end

    it "logs a command that failed, with the failure's message" do
      event    = failed_event(find_command, message: "[13:Unauthorized]: not authorized on blog",
                                            failure: BSON::Document.new("ok" => 0, "code" => 13))
      messages = semantic_logger_events { subscriber.failed(event) }

      assert_equal 1, messages.size, messages
      assert_semantic_logger_event(
        messages[0],
        level:            :debug,
        message:          "find failed",
        duration:         500.0,
        payload_includes: {
          collection: "articles",
          failure:    "[13:Unauthorized]: not authorized on blog"
        }
      )
    end

    it "logs a sensitive command without the command, which the driver redacts" do
      event    = succeeded_event({"saslStart" => 1, "mechanism" => "SCRAM-SHA-256", "payload" => "secret"},
                                 database: "admin")
      messages = semantic_logger_events { subscriber.succeeded(event) }

      assert_equal "saslStart", messages[0].message
      refute messages[0].payload.key?(:command)
      refute messages[0].payload.key?(:collection)
    end

    it "logs a command about the database without a collection" do
      messages = semantic_logger_events { subscriber.succeeded(succeeded_event({"listCollections" => 1})) }

      assert_equal "listCollections", messages[0].message
      refute messages[0].payload.key?(:collection)
    end

    it "logs the collection of a getMore" do
      command  = {"getMore" => BSON::Int64.new(123), "collection" => "articles", "batchSize" => 100}
      messages = semantic_logger_events { subscriber.succeeded(succeeded_event(command)) }

      assert_equal "articles", messages[0].payload[:collection]
    end

    it "logs nothing while the driver's logger is above :debug" do
      mongo = SemanticLogger::Logger.new("Mongo", :info)

      messages = Mongo::Logger.stub(:logger, mongo) do
        semantic_logger_events { subscriber.succeeded(succeeded_event(find_command)) }
      end

      assert_empty messages
    end

    it "reports a failure to log once, without failing the command" do
      failing = SemanticLogger::Logger.new("Mongo", :debug)
      failing.define_singleton_method(:debug) { |*| raise "broken" }
      internal = SemanticLogger::Test::CaptureLogEvents.new

      SemanticLogger.stub(:internal_logger, internal) do
        Mongo::Logger.stub(:logger, failing) do
          subscriber.succeeded(succeeded_event(find_command))
          subscriber.failed(failed_event(find_command, message: "failed"))
        end
      end

      assert_equal 1, internal.events.size
      assert_includes internal.events[0].message, "failed to log a MongoDB command"
    end

    it "redacts the application's filter parameters in the command" do
      appender = SemanticLogger.add_appender(appender: PayloadAppender.new)
      subscriber.succeeded(succeeded_event({"find" => "users", "filter" => {"password" => "secret"}}))
      SemanticLogger.flush

      # The dummy application filters :password.
      assert_equal({"password" => "[FILTERED]"}, appender.payloads.last[:command]["filter"])
    ensure
      SemanticLogger.remove_appender(appender) if appender
    end
  end

  describe "a client created once the application has initialized" do
    include MongoCommandEvents

    # A client that never connects: the driver builds its monitoring when it creates the client, and
    # starts no thread to find its servers.
    def client(**options)
      Mongo::Client.new(["db.example.com:27017"], database: "blog", server_selection_timeout: 0.1,
                                                  monitoring_io: false, **options)
    end

    after { @client&.close }

    it "logs each command as one structured entry, and not as the driver's text" do
      @client  = client
      event    = succeeded_event(find_command)
      messages = semantic_logger_events do
        @client.monitoring.started(Mongo::Monitoring::COMMAND, event.started_event)
        @client.monitoring.succeeded(Mongo::Monitoring::COMMAND, event)
      end

      assert_equal 1, messages.size, messages.map(&:message)
      assert_semantic_logger_event(messages[0], name: "Mongo", message: "find")
    end

    it "keeps the driver's text for a client given a logger of its own" do
      own      = SemanticLogger::Logger.new("OwnMongo", :debug)
      @client  = client(logger: own)
      event    = succeeded_event(find_command)
      messages = semantic_logger_events do
        @client.monitoring.started(Mongo::Monitoring::COMMAND, event.started_event)
        @client.monitoring.succeeded(Mongo::Monitoring::COMMAND, event)
      end

      text = messages.select { |message| message.name == "OwnMongo" }

      assert_equal 2, text.size, messages.map(&:message)
      assert_includes text[0].message, "STARTED"
      assert_includes text[1].message, "SUCCEEDED"
      assert_equal(["find"], messages.select { |message| message.name == "Mongo" }.map(&:message))
    end
  end
end
