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

  describe RailsSemanticLogger::Mongo::CommandLog do
    include MongoCommandEvents

    let(:command_log) { RailsSemanticLogger::Mongo::CommandLog.new }
    let(:logger) { Mongo::Logger.logger }

    it "replaces the driver's text of every client" do
      assert_includes Mongo::Monitoring::CommandLogSubscriber.ancestors,
                      RailsSemanticLogger::Extensions::Mongo::CommandLogSubscriber
    end

    # A subscriber for every client would log the commands of a client given a logger of its own too.
    it "logs through no subscriber of every client" do
      subscribers = Mongo::Monitoring::Global.subscribers[Mongo::Monitoring::COMMAND]
      ours        = subscribers.map(&:class).select { |klass| klass.name.to_s.start_with?("RailsSemanticLogger") }

      assert_equal [RailsSemanticLogger::Metrics::Mongo], ours
    end

    it "is supported by the driver in the bundle" do
      assert_predicate RailsSemanticLogger::Mongo::CommandLog, :supported?
    end

    it "leaves the driver's text alone when the driver gives no started event" do
      Mongo::Monitoring::Event::CommandSucceeded.stub(:method_defined?, false) do
        Mongo::Monitoring::CommandLogSubscriber.stub(:prepend, ->(*) { flunk "prepended" }) do
          refute_predicate RailsSemanticLogger::Mongo::CommandLog, :supported?
          RailsSemanticLogger::Mongo::CommandLog.attach
        end
      end
    end

    it "logs a command that succeeded, with its values in the payload" do
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(find_command)) }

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
          command_request_id:    7,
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
      messages = semantic_logger_events { command_log.failed(logger, event) }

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

    it "logs the number of documents that an insert writes, rather than the documents" do
      command  = {"insert"    => "articles", "ordered" => true,
                  "documents" => [{"title" => "One"}, {"title" => "Two"}, {"title" => "Three"}]}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal({"insert" => "articles", "ordered" => true}, messages[0].payload[:command])
      assert_equal 3, messages[0].payload[:documents_count]
      assert_equal "articles", messages[0].payload[:collection]
    end

    it "logs the number of updates and deletes, rather than each of them" do
      one     = {"q" => {"_id" => 1}, "u" => {"$set" => {"title" => "New"}}}
      update  = {"update" => "articles", "updates" => [one, one]}
      delete  = {"delete" => "articles", "deletes" => [{"q" => {"_id" => 1}, "limit" => 1}]}
      updated = semantic_logger_events { command_log.succeeded(logger, succeeded_event(update)) }
      deleted = semantic_logger_events { command_log.succeeded(logger, succeeded_event(delete)) }

      assert_equal({"update" => "articles"}, updated[0].payload[:command])
      assert_equal 2, updated[0].payload[:updates_count]
      assert_equal({"delete" => "articles"}, deleted[0].payload[:command])
      assert_equal 1, deleted[0].payload[:deletes_count]
    end

    it "logs a binary value anywhere in the command as its size" do
      chunk    = BSON::Binary.new("x" * 262_144)
      command  = {"find" => "fs.chunks", "filter" => {"$or" => [{"data" => chunk}, {"files_id" => 1}]}}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal(
        {"find" => "fs.chunks", "filter" => {"$or" => [{"data" => "<binary 262144 bytes>"}, {"files_id" => 1}]}},
        messages[0].payload[:command]
      )
    end

    it "logs a sensitive command without the command, which the driver redacts" do
      event    = succeeded_event({"saslStart" => 1, "mechanism" => "SCRAM-SHA-256", "payload" => "secret"},
                                 database: "admin")
      messages = semantic_logger_events { command_log.succeeded(logger, event) }

      assert_equal "saslStart", messages[0].message
      refute messages[0].payload.key?(:command)
      refute messages[0].payload.key?(:collection)
    end

    it "logs a command about the database without a collection" do
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event({"listCollections" => 1})) }

      assert_equal "listCollections", messages[0].message
      refute messages[0].payload.key?(:collection)
    end

    it "logs a command about a user without a collection" do
      messages = semantic_logger_events do
        command_log.succeeded(logger, succeeded_event({"dropUser" => "alice"}, database: "admin"))
      end

      assert_equal "dropUser", messages[0].message
      refute messages[0].payload.key?(:collection)
    end

    it "logs the collection of a search index command" do
      command  = {"createSearchIndexes" => "articles", "indexes" => [{"name" => "default"}]}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal "articles", messages[0].payload[:collection]
    end

    it "cuts each long String and Array in the command short, as the driver truncates its text" do
      command  = {"find" => "articles", "filter" => {"body" => "x" * 300, "_id" => {"$in" => (1..105).to_a}}}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }
      filter   = messages[0].payload[:command]["filter"]

      assert_equal "#{'x' * 250}...", filter["body"]
      assert_equal [*1..100], filter["_id"]["$in"]
      assert_equal 5, messages[0].payload[:omitted_elements_count]
    end

    # A marker in the Array, such as a String in an Array of numbers, would give it two types, which a store
    # that maps fields dynamically rejects.
    it "counts the elements left out of every Array that it cuts short, rather than marking them in it" do
      ids      = {"_id" => {"$in" => (1..105).to_a}}
      tags     = {"tags" => {"$all" => (1..120).map { |i| "tag#{i}" }}}
      command  = {"find" => "articles", "filter" => {"$or" => [ids, tags]}}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }
      either   = messages[0].payload[:command]["filter"]["$or"]

      assert_equal [*1..100], either[0]["_id"]["$in"]
      assert_equal((1..100).map { |i| "tag#{i}" }, either[1]["tags"]["$all"])
      assert_equal 25, messages[0].payload[:omitted_elements_count]
    end

    it "logs the whole command for a client that does not truncate its logs" do
      command  = {"find" => "articles", "filter" => {"body" => "x" * 300, "_id" => {"$in" => (1..105).to_a}}}
      messages = semantic_logger_events do
        command_log.succeeded(logger, succeeded_event(command), truncate: false)
      end

      assert_equal({"body" => "x" * 300, "_id" => {"$in" => (1..105).to_a}}, messages[0].payload[:command]["filter"])
      refute messages[0].payload.key?(:omitted_elements_count)
    end

    it "logs the collection of a getMore" do
      command  = {"getMore" => BSON::Int64.new(123), "collection" => "articles", "batchSize" => 100}
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal "articles", messages[0].payload[:collection]
    end

    # A formatter that writes any other object as its text, such as the OTLP one, would write the address
    # of a BSON number.
    it "logs each BSON number in the command as the Integer that it holds" do
      command  = {"getMore" => BSON::Int64.new(123), "collection" => "articles", "batchSize" => BSON::Int32.new(100)}
      killed   = {"killCursors" => "articles", "cursors" => [BSON::Int64.new(123), BSON::Int64.new(456)]}
      messages = semantic_logger_events do
        command_log.succeeded(logger, succeeded_event(command))
        command_log.succeeded(logger, succeeded_event(killed))
      end

      assert_equal({"getMore" => 123, "collection" => "articles", "batchSize" => 100}, messages[0].payload[:command])
      assert_kind_of Integer, messages[0].payload[:command]["getMore"]
      assert_equal({"killCursors" => "articles", "cursors" => [123, 456]}, messages[1].payload[:command])
    end

    it "logs a BSON timestamp in the command as its seconds and increment" do
      read_concern = {"level" => "majority", "afterClusterTime" => BSON::Timestamp.new(1_700_000_000, 3)}
      command      = {"find" => "articles", "filter" => {}, "readConcern" => read_concern}
      messages     = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal(
        {"level" => "majority", "afterClusterTime" => {"t" => 1_700_000_000, "i" => 3}},
        messages[0].payload[:command]["readConcern"]
      )
    end

    # As it leaves out the session that it numbers.
    it "leaves out the transaction number that the driver adds to a retryable write" do
      write    = {"insert" => "articles", "documents" => [{"title" => "One"}], "txnNumber" => BSON::Int64.new(1)}
      command  = write.merge(find_command.slice("lsid", "$clusterTime"))
      messages = semantic_logger_events { command_log.succeeded(logger, succeeded_event(command)) }

      assert_equal "insert", messages[0].message
      assert_equal({"insert" => "articles"}, messages[0].payload[:command])
      assert_equal 1, messages[0].payload[:documents_count]
    end

    it "logs nothing while the driver's logger is above :debug" do
      mongo    = SemanticLogger::Logger.new("Mongo", :info)
      messages = semantic_logger_events { command_log.succeeded(mongo, succeeded_event(find_command)) }

      assert_empty messages
    end

    it "reports a failure to log once, without failing the command" do
      failing = SemanticLogger::Logger.new("Mongo", :debug)
      failing.define_singleton_method(:debug) { |*| raise "broken" }
      internal = SemanticLogger::Test::CaptureLogEvents.new

      SemanticLogger.stub(:internal_logger, internal) do
        command_log.succeeded(failing, succeeded_event(find_command))
        command_log.failed(failing, failed_event(find_command, message: "failed"))
      end

      assert_equal 1, internal.events.size
      assert_includes internal.events[0].message, "failed to log a MongoDB command"
    end

    it "redacts the application's filter parameters in the command" do
      appender = SemanticLogger.add_appender(appender: PayloadAppender.new)
      command_log.succeeded(logger, succeeded_event({"find" => "users", "filter" => {"password" => "secret"}}))
      SemanticLogger.flush

      # The dummy application filters :password.
      assert_equal({"password" => "[FILTERED]"}, appender.payloads.last[:command]["filter"])
    ensure
      SemanticLogger.remove_appender(appender) if appender
    end
  end

  describe "a client" do
    include MongoCommandEvents

    # A client that never connects: the driver builds its monitoring when it creates the client, and
    # starts no thread to find its servers.
    def client(**options)
      Mongo::Client.new(["db.example.com:27017"], database: "blog", server_selection_timeout: 0.1,
                                                  monitoring_io: false, **options)
    end

    def run_command(client, event)
      semantic_logger_events do
        client.monitoring.started(Mongo::Monitoring::COMMAND, event.started_event)
        if event.is_a?(Mongo::Monitoring::Event::CommandFailed)
          client.monitoring.failed(Mongo::Monitoring::COMMAND, event)
        else
          client.monitoring.succeeded(Mongo::Monitoring::COMMAND, event)
        end
      end
    end

    after { @client&.close }

    it "logs each command as one structured entry, and not as the driver's text" do
      @client  = client
      messages = run_command(@client, succeeded_event(find_command))

      assert_equal 1, messages.size, messages.map(&:message)
      assert_semantic_logger_event(messages[0], name: "Mongo", message: "find")
    end

    it "logs a failed command as one structured entry, and not as the driver's text" do
      @client  = client
      messages = run_command(@client, failed_event(find_command, message: "denied"))

      assert_equal(["find failed"], messages.map(&:message))
    end

    it "logs the whole command for a client created with truncate_logs: false" do
      @client  = client(truncate_logs: false)
      messages = run_command(@client, succeeded_event({"find" => "articles", "filter" => {"body" => "x" * 300}}))

      assert_equal "x" * 300, messages[0].payload[:command]["filter"]["body"]
    end

    # Such as the client of Semantic Logger's MongoDB appender, each of whose inserts would otherwise be
    # logged as an entry, written by another insert, forever.
    it "keeps the driver's text, and logs no structured entry, for a client given a logger of its own" do
      own      = SemanticLogger::Logger.new("OwnMongo", :debug)
      @client  = client(logger: own)
      messages = run_command(@client, succeeded_event(find_command))

      assert_equal(%w[OwnMongo OwnMongo], messages.map(&:name), messages.map(&:message))
      assert_includes messages[0].message, "STARTED"
      assert_includes messages[1].message, "SUCCEEDED"
    end

    # The driver's subscriber reads Mongo::Logger.logger on each command, so a client created before
    # the engine replaced it logs through the replacement.
    it "logs the commands of a client created before the driver's logger was replaced" do
      @client     = client
      replacement = SemanticLogger::Logger.new("Mongo", :debug)

      messages = Mongo::Logger.stub(:logger, replacement) { run_command(@client, succeeded_event(find_command)) }

      assert_equal 1, messages.size, messages.map(&:message)
      assert_semantic_logger_event(messages[0], name: "Mongo", message: "find")
    end
  end
end
