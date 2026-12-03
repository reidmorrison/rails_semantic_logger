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

      def report(connections)
        server = Server.new(Array.new(connections) { Object.new }, executor)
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

      it "reports no idle threads below zero, when a thread starts between two readings" do
        executor.length = 2

        assert_equal [0, "{thread}"], report(1)[["rails.action_cable.worker_pool.thread.count", state("idle")]]
      end

      it "reports the server of Action Cable through its logger, each time the metrics are collected" do
        # Loaded, as Action Cable's load hook, from which it is reported, runs only once it loads.
        ::ActionCable.server
        metrics = semantic_logger_metrics { RailsSemanticLogger::Metrics::ActionCableServer.attach }

        assert_metric(metrics, name:  "rails.action_cable.connection.count", kind: :up_down_counter,
                               value: ::ActionCable.server.connections.size, unit: "{connection}",
                               scope: "ActionCable")
      end
    end
  end
end
