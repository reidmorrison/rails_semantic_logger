require_relative "../test_helper"

module Metrics
  class ActionCableServerTest < Minitest::Test
    # Keeps what is reported, as the object that Semantic Logger's observe_metrics yields would send it.
    class Reported < Hash
      def up_down_counter(name, value, unit:, dimensions: nil)
        raise ArgumentError, "Reported twice: #{name} #{dimensions}" if key?([name, dimensions])

        self[[name, dimensions]] = [value, unit]
      end
    end

    # Stands in for an Action Cable server, whose worker pool raises when asked for while it has no
    # connections, as asking for it creates one.
    class Server
      attr_reader :connections

      def initialize(connections, executor)
        @connections = connections
        @executor    = executor
      end

      def worker_pool
        raise "Asked for the worker pool of a server without connections" if connections.empty?

        Struct.new(:executor).new(@executor)
      end
    end

    # Stands in for a Rails 8.2 Action Cable server, whose WebSocket server holds the worker pool.
    class WebSocketServerOwner
      attr_reader :connections, :websocket_server

      def initialize(connections, executor)
        @connections      = connections
        @websocket_server = Server.new(connections, executor)
      end
    end

    # Stands in for the Concurrent::ThreadPoolExecutor of Action Cable's worker pool.
    class Executor
      attr_accessor :active_count, :length, :queue_length, :max_length

      def initialize(active_count:, length:, queue_length:, max_length:)
        @active_count = active_count
        @length       = length
        @queue_length = queue_length
        @max_length   = max_length
      end
    end

    describe RailsSemanticLogger::Metrics::ActionCableServer do
      let(:executor) { Executor.new(active_count: 3, length: 4, queue_length: 7, max_length: 8) }

      def report(connections, server_class: Server)
        server = server_class.new(Array.new(connections) { Object.new }, executor)
        Reported.new.tap { |metrics| RailsSemanticLogger::Metrics::ActionCableServer.new(server).report(metrics) }
      end

      def state(value)
        {"rails.action_cable.worker_pool.thread.state" => value}
      end

      it "reports the connections, and the worker pool's pending tasks and threads" do
        assert_equal(
          {
            ["rails.action_cable.connection.count", nil]                   => [2, "{connection}"],
            ["rails.action_cable.worker_pool.pending_tasks", nil]          => [7, "{task}"],
            ["rails.action_cable.worker_pool.thread.count", state("busy")] => [3, "{thread}"],
            ["rails.action_cable.worker_pool.thread.count", state("idle")] => [1, "{thread}"],
            ["rails.action_cable.worker_pool.thread.limit", nil]           => [8, "{thread}"]
          },
          report(2)
        )
      end

      it "reports no connections, and leaves the worker pool alone, while there are none" do
        assert_equal({["rails.action_cable.connection.count", nil] => [0, "{connection}"]}, report(0))
      end

      it "reports the worker pool of the server's WebSocket server, which holds it from Rails 8.2" do
        reported = report(2, server_class: WebSocketServerOwner)

        assert_equal [7, "{task}"], reported[["rails.action_cable.worker_pool.pending_tasks", nil]]
      end

      it "leaves the WebSocket server's worker pool alone while there are no connections" do
        assert_equal({["rails.action_cable.connection.count", nil] => [0, "{connection}"]},
                     report(0, server_class: WebSocketServerOwner))
      end

      it "reports no idle threads below zero, when a thread starts between two readings" do
        executor.length = 2

        assert_equal [0, "{thread}"], report(1)[["rails.action_cable.worker_pool.thread.count", state("idle")]]
      end

      describe ".attach" do
        # Each server built while the metrics are captured registers its observer with them.
        def collect(&block)
          semantic_logger_metrics do
            RailsSemanticLogger::Metrics::ActionCableServer.attach
            block&.call
          end
        end

        def connection_counts(metrics)
          metrics.select { |metric| metric.name == "rails.action_cable.connection.count" }
        end

        it "reports a server built afterwards, through its logger, each time the metrics are collected" do
          server  = nil
          metrics = collect { server = ::ActionCable::Server::Base.new }

          assert_metric(metrics, name:  "rails.action_cable.connection.count", kind: :up_down_counter,
                                 value: server.connections.size, unit: "{connection}", scope: "ActionCable")
        end

        it "reports only the latest of several servers" do
          metrics = collect { 2.times { ::ActionCable::Server::Base.new } }

          assert_equal 1, connection_counts(metrics).size
        end

        it "reports its own copy of the server in a process forked from one that had no connections" do
          metrics = collect do
            ::ActionCable::Server::Base.new
            RailsSemanticLogger::Metrics::ActionCableServer.forked
          end

          assert_equal 1, connection_counts(metrics).size
        end

        it "reports only its own connections in a process forked from one with connections" do
          inherited = Object.new
          list      = [inherited]
          metrics   = collect do
            server = ::ActionCable::Server::Base.new
            server.define_singleton_method(:connections) { list }
            RailsSemanticLogger::Metrics::ActionCableServer.forked
            list << Object.new << Object.new
          end

          assert_equal [2], connection_counts(metrics).map(&:value)
        end

        it "notes the inherited connections in the child of a fork, and reports only the others" do
          skip "fork is not available" unless Process.respond_to?(:fork)

          list   = [Object.new, Object.new]
          server = nil
          collect do
            server = ::ActionCable::Server::Base.new
            server.define_singleton_method(:connections) { list }
          end
          reader, writer = IO.pipe
          pid = fork do
            reader.close
            list << Object.new
            metrics = Struct.new(:counts) do
              def up_down_counter(name, value, **)
                counts << value if name == "rails.action_cable.connection.count"
              end
            end.new([])
            inherited = RailsSemanticLogger::Metrics::ActionCableServer.instance_variable_get(:@inherited)
            RailsSemanticLogger::Metrics::ActionCableServer.new(server, inherited).report(metrics)
            writer.write(metrics.counts.inspect)
            exit!(0)
          end
          writer.close
          Process.wait(pid)

          assert_equal "[1]", reader.read
        end

        it "is attached by the engine before the application's initializers, which can build a server" do
          # Attached by the engine as the logger was initialized, before the dummy application's
          # initializers, and never again by Metrics.attach.
          assert_includes ::ActionCable::Server::Base.ancestors, RailsSemanticLogger::Metrics::ActionCableServer::Built

          metrics = semantic_logger_metrics { ::ActionCable::Server::Base.new }

          assert_equal 1, connection_counts(metrics).size
        end
      end
    end
  end
end
