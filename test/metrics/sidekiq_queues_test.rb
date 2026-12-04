require_relative "../test_helper"
require "sidekiq/api"

module Metrics
  class SidekiqQueuesTest < Minitest::Test
    # Keeps what is reported, as the object that Semantic Logger's observe_metrics yields would send it.
    class Reported < Hash
      def gauge(name, value, unit:, dimensions:)
        raise ArgumentError, "Reported twice: #{name} #{dimensions}" if key?([name, dimensions])

        self[[name, dimensions]] = [value, unit]
      end
    end

    # Stands in for Sidekiq's configuration, keeping the hooks registered for each event.
    class Config
      def hooks
        @hooks ||= Hash.new { |hash, event| hash[event] = [] }
      end

      def on(event, &block)
        hooks[event] << block
      end

      def fire(event)
        hooks[event].each(&:call)
      end
    end

    # Stands in for a queue of Sidekiq's API.
    class Queue
      attr_reader :name, :size, :latency

      def initialize(name, size, latency)
        @name    = name
        @size    = size
        @latency = latency
      end
    end

    describe RailsSemanticLogger::Metrics::SidekiqQueues do
      let(:queues) { [Queue.new("default", 3, 12.5), Queue.new("mailers", 0, 0)] }

      def key(name, queue)
        ["sidekiq.queue.#{name}", {"messaging.destination.name" => queue}]
      end

      it "reports the jobs in each queue, and how long the oldest has waited, 0 for an empty queue" do
        reported = Sidekiq::Queue.stub(:all, queues) do
          Reported.new.tap { |metrics| RailsSemanticLogger::Metrics::SidekiqQueues.new.report(metrics) }
        end

        assert_equal(
          {
            key("depth", "default")   => [3, "{job}"],
            key("latency", "default") => [12.5, "s"],
            key("depth", "mailers")   => [0, "{job}"],
            key("latency", "mailers") => [0.0, "s"]
          },
          reported
        )
      end

      describe ".attach" do
        let(:config) { Config.new }

        def collect
          Sidekiq::Queue.stub(:all, queues) do
            semantic_logger_metrics do
              RailsSemanticLogger::Metrics::SidekiqQueues.attach(config)
              yield if block_given?
            end
          end
        end

        it "reports nothing before Sidekiq has started" do
          assert_empty collect
        end

        it "reports the queues through Sidekiq's logger once Sidekiq has started" do
          metrics = collect { config.fire(:startup) }

          assert_metric(metrics, name: "sidekiq.queue.depth", kind: :gauge, value: 3, unit: "{job}",
                                 dimensions: {"messaging.destination.name" => "default"}, scope: "Sidekiq")
        end

        it "reports once, when Sidekiq starts again" do
          metrics = collect { 2.times { config.fire(:startup) } }

          assert_equal(1, metrics.count { |metric| metric.name == "sidekiq.queue.depth" && metric.value == 3 })
        end

        it "reports nothing once Sidekiq has shut down" do
          metrics = collect do
            config.fire(:startup)
            config.fire(:shutdown)
          end

          assert_empty metrics
        end

        it "reports nothing in a process forked from the one that started" do
          metrics = collect { Process.stub(:pid, Process.pid + 1) { config.fire(:startup) } }

          assert_empty metrics
        end
      end
    end
  end
end
