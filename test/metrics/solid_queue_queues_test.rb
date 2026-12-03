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

      # The tables that Solid Queue's install generator creates, with the columns these metrics read:
      # temporary ones, which leave the test database unchanged.
      before do
        connection = ActiveRecord::Base.connection
        connection.create_table(:solid_queue_ready_executions, temporary: true, force: true) do |t|
          t.bigint :job_id, null: false
          t.string :queue_name, null: false
          t.integer :priority, default: 0, null: false
          t.datetime :created_at, null: false
        end
        connection.create_table(:solid_queue_jobs, temporary: true, force: true) do |t|
          t.string :queue_name, null: false
          t.datetime :finished_at
        end
        SolidQueue::ReadyExecution.reset_column_information
        SolidQueue::Job.reset_column_information
      end

      after do
        ActiveRecord::Base.connection.drop_table(:solid_queue_ready_executions, if_exists: true)
        ActiveRecord::Base.connection.drop_table(:solid_queue_jobs, if_exists: true)
      end

      # A job that Solid Queue keeps, in its queue, such as one that finished.
      def kept(queue)
        connection = ActiveRecord::Base.connection
        connection.execute("INSERT INTO solid_queue_jobs (queue_name) VALUES (#{connection.quote(queue)})")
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

      it "reports nothing before a queue has had ready jobs, or has jobs that Solid Queue keeps" do
        assert_empty report
      end

      it "reports 0 from the first reading for each queue that Solid Queue lists, without ready jobs" do
        kept("default")
        kept("mailers")

        reported = report

        assert_equal [0, "{job}"], reported[key("depth", "default")]
        assert_equal [0.0, "s"], reported[key("latency", "mailers")]
      end

      def report_at(time)
        Reported.new.tap { |metrics| queues.report(metrics, now: time) }
      end

      it "lists the queues of the jobs that Solid Queue keeps again only once LIST_INTERVAL has passed" do
        report_at(now)
        kept("default")

        assert_empty report_at(now + RailsSemanticLogger::Metrics::SolidQueueQueues::LIST_INTERVAL - 1)
        assert_equal [0, "{job}"],
                     report_at(now + RailsSemanticLogger::Metrics::SolidQueueQueues::LIST_INTERVAL)[key("depth",
                                                                                                        "default")]
      end

      it "stops reporting a queue that Solid Queue no longer lists, once it has no ready jobs" do
        kept("legacy")
        ready("current", 1)
        report_at(now)
        ActiveRecord::Base.connection.execute("DELETE FROM solid_queue_jobs")
        SolidQueue::ReadyExecution.delete_all
        interval = RailsSemanticLogger::Metrics::SolidQueueQueues::LIST_INTERVAL

        reported = report_at(now + interval)

        refute reported.key?(key("depth", "legacy"))
        assert_equal [0, "{job}"], reported[key("depth", "current")]
        assert_equal [0.0, "s"], reported[key("latency", "current")]

        reported = report_at(now + (2 * interval))

        refute reported.key?(key("depth", "current"))
      end

      it "keeps reporting a queue with ready jobs that Solid Queue does not list" do
        ready("default", 1)

        reported = report_at(now + RailsSemanticLogger::Metrics::SolidQueueQueues::LIST_INTERVAL)

        assert_equal [1, "{job}"], reported[key("depth", "default")]
      end

      it "lists the queues again at the next reading when listing them fails" do
        SolidQueue::Queue.stub(:all, -> { raise ActiveRecord::ConnectionNotEstablished }) do
          assert_raises(ActiveRecord::ConnectionNotEstablished) { report }
        end
        kept("default")

        assert_equal [0, "{job}"], report[key("depth", "default")]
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
        # Restored as other tests leave it: Semantic Logger has no public way to read whether a logger
        # has a level of its own.
        level = ActiveRecord::Base.logger.level
        ready("default", 1)
        ActiveRecord::Base.logger.level = nil

        messages = semantic_logger_events { report }

        assert_empty messages.select { |message| message.name == "ActiveRecord::Base" },
                     -> { messages.collect(&:to_h).ai }
      ensure
        ActiveRecord::Base.logger.level = level
      end
    end

    # Stands in for Semantic Logger's Metric::Observer, which observe_metrics returns.
    Observer = Struct.new(:block, :removed) do
      def remove = self.removed = true
    end

    describe "RailsSemanticLogger::Metrics::SolidQueueQueues.attach" do
      let(:starts) { [] }
      let(:stops) { [] }
      let(:observers) { [] }
      let(:reported) { [] }

      before do
        SolidQueue.stub(:on_start, ->(&block) { starts << block }) do
          SolidQueue.stub(:on_stop, ->(&block) { stops << block }) do
            RailsSemanticLogger::Metrics::SolidQueueQueues.attach
          end
        end
      end

      # Runs the supervisor's start hooks.
      def start
        observed = observers
        logger   = Object.new
        logger.define_singleton_method(:observe_metrics) { |&block| Observer.new(block).tap { |o| observed << o } }
        queues   = Object.new
        sink     = reported
        queues.define_singleton_method(:report) { |metrics| sink << metrics }
        RailsSemanticLogger::Metrics::SolidQueueQueues.stub(:new, queues) do
          SolidQueue.stub(:logger, logger) { starts.each { |hook| hook.call(Object.new) } }
        end
      end

      it "reports the queues only from the process of Solid Queue's supervisor, once it starts" do
        assert_equal 1, starts.size
        assert_empty observers

        start

        assert_equal 1, observers.size
        observers.first.block.call(:supervisor)
        # A worker that Solid Queue forked from the supervisor after it started.
        Process.stub(:pid, Process.pid + 1) { observers.first.block.call(:worker) }

        assert_equal [:supervisor], reported
      end

      it "stops reporting them when the supervisor stops, and reports them once when it starts again" do
        start
        stops.each { |hook| hook.call(Object.new) }

        assert observers.first.removed

        start

        assert_equal [true, nil], observers.map(&:removed)
      end

      it "reports them once when a supervisor starts again without stopping" do
        start
        start

        assert_equal [true, nil], observers.map(&:removed)
      end
    end
  end
end
