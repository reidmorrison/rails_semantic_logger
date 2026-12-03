require_relative "../test_helper"

module Metrics
  class SolidQueueQueuesTest < Minitest::Test
    # Keeps what is reported, as the object that Semantic Logger's observe_metrics yields would send it.
    class Reported < Hash
      def gauge(name, value, unit:, dimensions:)
        raise ArgumentError, "Reported twice: #{name} #{dimensions}" if key?([name, dimensions])

        self[[name, dimensions]] = [value, unit]
      end
    end

    describe RailsSemanticLogger::Metrics::SolidQueueQueues do
      let(:now) { Time.current }
      let(:queues) { RailsSemanticLogger::Metrics::SolidQueueQueues.new }

      # The table that Solid Queue's install generator creates, with the columns these metrics read: a
      # temporary one, which leaves the test database unchanged.
      before do
        ActiveRecord::Base.connection.create_table(:solid_queue_ready_executions, temporary: true, force: true) do |t|
          t.bigint :job_id, null: false
          t.string :queue_name, null: false
          t.integer :priority, default: 0, null: false
          t.datetime :created_at, null: false
        end
        SolidQueue::ReadyExecution.reset_column_information
      end

      after do
        ActiveRecord::Base.connection.drop_table(:solid_queue_ready_executions, if_exists: true)
      end

      def ready(queue, age)
        connection = ActiveRecord::Base.connection
        connection.execute(
          "INSERT INTO solid_queue_ready_executions (job_id, queue_name, priority, created_at) " \
          "VALUES (#{rand(1_000_000)}, #{connection.quote(queue)}, 0, #{connection.quote(now.utc - age)})"
        )
      end

      def report
        Reported.new.tap { |metrics| queues.report(metrics, now: now) }
      end

      def key(name, queue)
        ["solid_queue.queue.#{name}", {"messaging.destination.name" => queue}]
      end

      it "reports the jobs ready in each queue, and how long the oldest of them has waited" do
        ready("default", 30)
        ready("default", 5)
        ready("mailers", 2)

        reported = report

        assert_equal [2, "{job}"], reported[key("depth", "default")]
        assert_equal [1, "{job}"], reported[key("depth", "mailers")]
        assert_in_delta 30, reported[key("latency", "default")].first, 0.01
        assert_equal "s", reported[key("latency", "default")].last
        assert_in_delta 2, reported[key("latency", "mailers")].first, 0.01
      end

      it "reports nothing before a queue has had ready jobs" do
        assert_empty report
      end

      it "reports 0 for a queue that has had ready jobs, once it has none" do
        ready("default", 3)
        report
        SolidQueue::ReadyExecution.delete_all

        reported = report

        assert_equal [0, "{job}"], reported[key("depth", "default")]
        assert_equal [0.0, "s"], reported[key("latency", "default")]
      end

      it "never reports a negative latency, when the clock of the host that made a job ready is ahead" do
        ready("default", -10)

        assert_in_delta(0.0, report[key("latency", "default")].first)
      end

      # Silencing applies to a logger without a level of its own, as Active Record's has at boot: other
      # tests leave it with one.
      it "logs no query" do
        ready("default", 1)
        ActiveRecord::Base.logger.level = nil

        messages = semantic_logger_events { report }

        assert_empty messages.select { |message| message.name == "ActiveRecord::Base" },
                     -> { messages.collect(&:to_h).ai }
      end
    end

    describe "RailsSemanticLogger::Metrics::SolidQueueQueues.attach" do
      it "reports the queues only from the process of Solid Queue's supervisor, once it starts" do
        hooks     = []
        observers = []
        logger    = Object.new
        logger.define_singleton_method(:observe_metrics) { |&block| observers << block }

        SolidQueue.stub(:on_start, ->(&block) { hooks << block }) do
          RailsSemanticLogger::Metrics::SolidQueueQueues.attach
        end

        assert_equal 1, hooks.size
        assert_empty observers

        reported = []
        queues   = Object.new
        queues.define_singleton_method(:report) { |metrics| reported << metrics }
        RailsSemanticLogger::Metrics::SolidQueueQueues.stub(:new, queues) do
          SolidQueue.stub(:logger, logger) { hooks.first.call(Object.new) }
        end

        assert_equal 1, observers.size

        observers.first.call(:supervisor)
        # A worker that Solid Queue forked from the supervisor after it started.
        Process.stub(:pid, Process.pid + 1) { observers.first.call(:worker) }

        assert_equal [:supervisor], reported
      end
    end
  end
end
