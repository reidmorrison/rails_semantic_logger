require_relative "../test_helper"
require "puma"
require "puma/plugin/rails_semantic_logger"

module Metrics
  class PumaTest < Minitest::Test
    # Keeps what is reported, as the object that Semantic Logger's observe_metrics yields would send it.
    class Reported < Hash
      def up_down_counter(name, value, unit:, dimensions:)
        raise ArgumentError, "Reported twice: #{name} #{dimensions}" if key?([name, dimensions])

        self[[name, dimensions]] = [value, unit]
      end
    end

    describe RailsSemanticLogger::Metrics::Puma do
      # Puma's stats of a single process: 5 threads of 8 started, 4 of them busy, and 2 requests waiting,
      # which Puma's busy_threads counts too.
      let(:status) { {backlog: 2, running: 5, pool_capacity: 4, max_threads: 8, busy_threads: 6} }

      def report(stats)
        Reported.new.tap { |metrics| RailsSemanticLogger::Metrics::Puma.new(stats).report(metrics) }
      end

      def key(name, worker: nil, state: nil)
        dimensions = {}
        dimensions["puma.worker.index"] = worker if worker
        dimensions["puma.thread_pool.thread.state"] = state if state
        ["puma.thread_pool.#{name}", dimensions]
      end

      it "reports the threads by state, their limit, and the requests waiting for one" do
        assert_equal(
          {
            key("thread.count", state: "busy") => [4, "{thread}"],
            key("thread.count", state: "idle") => [1, "{thread}"],
            key("thread.limit")                => [8, "{thread}"],
            key("pending_requests")            => [2, "{request}"]
          },
          report(status.merge(started_at: "2026-12-03T00:00:00Z"))
        )
      end

      it "reports each worker of a cluster by its index, leaving out one that has yet to check in" do
        stats = {
          workers:       3,
          worker_status: [
            {index: 0, pid: 11, last_status: status},
            {index: 1, pid: 12, last_status: status.merge(running: 8, pool_capacity: 0, backlog: 9, busy_threads: 17)},
            {index: 2, pid: 13, last_status: {}}
          ]
        }

        reported = report(stats)

        assert_equal [4, "{thread}"], reported[key("thread.count", worker: 0, state: "busy")]
        assert_equal [8, "{thread}"], reported[key("thread.count", worker: 1, state: "busy")]
        assert_equal [0, "{thread}"], reported[key("thread.count", worker: 1, state: "idle")]
        assert_equal [9, "{request}"], reported[key("pending_requests", worker: 1)]
        assert_equal 8, reported.size
      end

      describe "with Puma 8's threads for io-bound requests, which can exceed max_threads" do
        # Puma's stats of a ThreadPool with max_threads 2 and max_io_threads 2, whose 4 threads were
        # marked as io-bound.
        let(:io_bound) do
          {backlog: 0, running: 4, pool_capacity: 0, busy_threads: 4, io_threads: 4, backlog_max: 4, max_threads: 2}
        end

        it "reports every thread that handles a request as busy" do
          reported = report(io_bound)

          assert_equal [4, "{thread}"], reported[key("thread.count", state: "busy")]
          assert_equal [0, "{thread}"], reported[key("thread.count", state: "idle")]
          assert_equal [2, "{thread}"], reported[key("thread.limit")]
        end

        it "reports the threads that wait for a request as idle" do
          reported = report(io_bound.merge(busy_threads: 3, io_threads: 3, backlog_max: 3))

          assert_equal [3, "{thread}"], reported[key("thread.count", state: "busy")]
          assert_equal [1, "{thread}"], reported[key("thread.count", state: "idle")]
        end
      end

      describe "with Puma before 6.6, whose stats have no busy_threads" do
        let(:status) { {backlog: 2, running: 5, pool_capacity: 4, max_threads: 8} }

        it "reports as busy the threads that Puma could not give a request" do
          reported = report(status)

          assert_equal [4, "{thread}"], reported[key("thread.count", state: "busy")]
          assert_equal [1, "{thread}"], reported[key("thread.count", state: "idle")]
        end

        it "reports no more busy threads than have started" do
          reported = report(status.merge(running: 1, pool_capacity: 0))

          assert_equal [1, "{thread}"], reported[key("thread.count", state: "busy")]
          assert_equal [0, "{thread}"], reported[key("thread.count", state: "idle")]
        end
      end

      it "reports nothing for stats without a thread pool" do
        assert_empty report({started_at: "2026-12-03T00:00:00Z"})
      end

      describe ".attach" do
        let(:launcher) { Struct.new(:stats).new(status) }

        before do
          @attached = RailsSemanticLogger::Metrics.attached?
          RailsSemanticLogger::Metrics.instance_variable_set(:@attached, true)
        end
        after { RailsSemanticLogger::Metrics.instance_variable_set(:@attached, @attached) }

        it "reports the stats of the launcher through Puma's logger, each time the metrics are collected" do
          metrics = semantic_logger_metrics { RailsSemanticLogger::Metrics::Puma.attach(launcher) }

          assert_metric(metrics, name: "puma.thread_pool.thread.limit", kind: :up_down_counter, value: 8,
                                 unit: "{thread}", scope: "Puma")
        end

        it "reports nothing while the Rails metrics are not recorded" do
          RailsSemanticLogger::Metrics.instance_variable_set(:@attached, false)

          assert_empty(semantic_logger_metrics { RailsSemanticLogger::Metrics::Puma.attach(launcher) })
        end

        it "reports nothing in a process other than the one that attached it, such as a worker it forked" do
          metrics = semantic_logger_metrics do
            # Attached in another process, so that the observer is called in a process forked from it.
            Process.stub(:pid, Process.pid + 1) { RailsSemanticLogger::Metrics::Puma.attach(launcher) }
          end

          assert_empty metrics
        end
      end
    end

    # Stand in for Puma's launcher and its events, keeping the hooks registered.
    Events = Struct.new(:hooks) do
      def after_booted(&block) = hooks << block
    end
    Launcher = Struct.new(:events, :stats)

    describe "Puma's plugin" do
      it "attaches the metrics of the launcher once Puma has booted" do
        launcher = Launcher.new(Events.new([]), {})
        attached = []

        RailsSemanticLogger::Metrics::Puma.stub(:attach, ->(given) { attached << given }) do
          Puma::Plugins.find("rails_semantic_logger").new.start(launcher)

          assert_empty attached

          launcher.events.hooks.each(&:call)

          assert_equal [launcher], attached
        end
      end
    end
  end
end
