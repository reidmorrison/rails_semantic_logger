require_relative "test_helper"

class ActiveJobTest < Minitest::Test
  if defined?(ActiveJob)
    class MyJob < ActiveJob::Base
      queue_as :my_jobs

      def perform(record)
        "Received: #{record}"
      end
    end

    class SensitiveJob < ActiveJob::Base
      queue_as :my_jobs

      if Rails.version.to_f >= 6.1
        self.log_arguments = false
      else
        def self.log_arguments?
          false
        end
      end

      def perform(record)
        "Received: #{record}"
      end
    end

    class LoggingJob < ActiveJob::Base
      queue_as :my_jobs

      def perform
        logger.info("Working")
      end
    end

    class TestModel
      include GlobalID::Identification

      def id
        15
      end
    end
  end

  describe "ActiveJob" do
    before do
      skip "Older rails does not support ActiveJob" unless defined?(ActiveJob)
    end

    describe ".perform_now" do
      it "sets the ActiveJob logger" do
        assert_kind_of SemanticLogger::Logger, MyJob.logger
      end

      it "runs the job" do
        MyJob.perform_now("hello")
      end

      # Rails' own Active Job log subscriber logs text lines with no payload, so this fails if
      # that subscriber is still attached, instead of or next to this gem's.
      it "logs the start and the finish once each, with a structured payload" do
        messages = semantic_logger_events do
          MyJob.perform_now("hello")
        end

        assert_equal %w[perform_start.active_job perform.active_job],
                     messages.map { |message| message.payload&.fetch(:event_name, nil) },
                     messages
        assert_semantic_logger_event(
          messages[0],
          level:            :info,
          message_includes: "Performing ActiveJobTest::MyJob",
          payload_includes: {event_name: "perform_start.active_job", job_class: "ActiveJobTest::MyJob"}
        )
        assert_semantic_logger_event(
          messages[1],
          level:            :info,
          message_includes: "Performed ActiveJobTest::MyJob",
          payload_includes: {event_name: "perform.active_job", job_class: "ActiveJobTest::MyJob"}
        )
      end

      it "logs the time that the process spent in garbage collection on the finish entry, and no allocations" do
        messages = semantic_logger_events { MyJob.perform_now("hello") }

        refute messages[0].payload.key?(:gc_time), messages[0].payload
        assert_kind_of Float, messages[1].payload[:gc_time]
        refute messages[1].payload.key?(:allocations), messages[1].payload
      end

      it "tags what the job logs with the named tags job_class and job_id, and no positional tags" do
        job      = LoggingJob.new
        messages = semantic_logger_events { job.perform_now }
        working  = messages.find { |message| message.message == "Working" }

        refute_nil working, messages
        assert_equal({job_class: "ActiveJobTest::LoggingJob", job_id: job.job_id}, working.named_tags)
        assert_empty working.tags
        messages.each do |message|
          assert_equal({job_class: "ActiveJobTest::LoggingJob", job_id: job.job_id}, message.named_tags,
                       message.inspect)
        end
      end
    end

    describe "Logging::LogSubscriber" do
      before do
        skip "Older rails does not support ActiveSupport::Notification" unless defined?(ActiveSupport::Notifications)
      end

      let(:subscriber) { RailsSemanticLogger::ActiveJob::LogSubscriber.new }

      let(:event) do
        ActiveSupport::Notifications::Event.new(event_name, 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload)
      end

      let(:event_name) { "enqueue.active_job" }

      let(:payload) do
        {
          adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
          job:     job
        }
      end

      let(:job) do
        MyJob.new(TestModel.new, 1, "string", foo: "bar")
      end

      %i[enqueue enqueue_at perform_start perform].each do |method|
        describe "##{method}" do
          specify do
            job.stub(:scheduled_at, Time.zone.now.to_i) do
              assert ActiveJob::Base.logger.info
              subscriber.public_send(method, event)
            end
          end
        end
      end

      describe "#perform with exception object" do
        let(:event_name) { "perform.active_job" }

        let(:payload) do
          {
            adapter:          ActiveJob::QueueAdapters::InlineAdapter.new,
            job:              job,
            exception_object: ArgumentError.new("error")
          }
        end

        it "logs messages" do
          messages = semantic_logger_events do
            subscriber.perform(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :error,
            name:             "ActiveJob::Base",
            message_includes: "Error performing ActiveJobTest::MyJob",
            metric:           :nil,
            payload_includes: {
              job_class:  "ActiveJobTest::MyJob",
              queue:      "my_jobs",
              event_name: "perform.active_job"
            }
          )
          assert_includes messages[0].payload, :job_id

          exception = messages[0].exception

          assert_kind_of ArgumentError, exception
          assert_equal "error", exception.message
        end
      end

      describe "#enqueue with exception object" do
        let(:event_name) { "enqueue.active_job" }

        let(:payload) do
          {
            adapter:          ActiveJob::QueueAdapters::InlineAdapter.new,
            job:              job,
            exception_object: ArgumentError.new("error")
          }
        end

        it "logs message" do
          messages = semantic_logger_events do
            subscriber.enqueue(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :error,
            name:             "ActiveJob::Base",
            message_includes: "Failed enqueuing ActiveJobTest::MyJob",
            metric:           :nil,
            payload_includes: {
              job_class:  "ActiveJobTest::MyJob",
              queue:      "my_jobs",
              event_name: "enqueue.active_job"
            }
          )
          assert_includes messages[0].payload, :job_id
          # The exception is the entry's own, not text in the message.
          assert_equal "Failed enqueuing ActiveJobTest::MyJob to Inline(my_jobs)", messages[0].message

          exception = messages[0].exception

          assert_kind_of ArgumentError, exception
          assert_equal "error", exception.message
        end
      end

      describe "#enqueue with throwing :abort" do
        let(:event_name) { "enqueue.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            aborted: true
          }
        end

        it "logs message" do
          messages = semantic_logger_events do
            subscriber.enqueue(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :info,
            name:             "ActiveJob::Base",
            message_includes: "Failed enqueuing ActiveJobTest::MyJob",
            payload_includes: {
              job_class:  "ActiveJobTest::MyJob",
              queue:      "my_jobs",
              event_name: "enqueue.active_job"
            }
          )
          assert_match(/Failed enqueuing .*, a before_enqueue callback halted the enqueuing execution/,
                       messages[0].message)
          assert_includes messages[0].payload, :job_id
          assert messages[0].payload[:aborted]
        end
      end

      describe "#enqueue_at with exception object" do
        let(:event_name) { "enqueue.active_job" }

        let(:payload) do
          {
            adapter:          ActiveJob::QueueAdapters::InlineAdapter.new,
            job:              job,
            exception_object: ArgumentError.new("error")
          }
        end

        it "logs message" do
          messages = semantic_logger_events do
            subscriber.enqueue_at(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :error,
            name:             "ActiveJob::Base",
            message_includes: "Failed enqueuing ActiveJobTest::MyJob",
            metric:           :nil,
            payload_includes: {
              job_class:  "ActiveJobTest::MyJob",
              queue:      "my_jobs",
              event_name: "enqueue.active_job"
            }
          )
          assert_includes messages[0].payload, :job_id
          # The exception is the entry's own, not text in the message.
          assert_equal "Failed enqueuing ActiveJobTest::MyJob to Inline(my_jobs)", messages[0].message

          exception = messages[0].exception

          assert_kind_of ArgumentError, exception
          assert_equal "error", exception.message
        end
      end

      describe "#enqueue_at with throwing :abort" do
        let(:event_name) { "enqueue.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            aborted: true
          }
        end

        it "logs message" do
          messages = semantic_logger_events do
            subscriber.enqueue_at(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :info,
            name:             "ActiveJob::Base",
            message_includes: "Failed enqueuing ActiveJobTest::MyJob",
            payload_includes: {
              job_class:  "ActiveJobTest::MyJob",
              queue:      "my_jobs",
              event_name: "enqueue.active_job"
            }
          )
          assert_match(/Failed enqueuing .*, a before_enqueue callback halted the enqueuing execution/,
                       messages[0].message)
          assert_includes messages[0].payload, :job_id
          assert messages[0].payload[:aborted]
        end
      end

      describe "#enqueue_all" do
        before do
          skip "enqueue_all requires Rails 7.1+" unless Rails.version.to_f >= 7.1
        end

        let(:event_name) { "enqueue_all.active_job" }

        let(:adapter) { ActiveJob::QueueAdapters::InlineAdapter.new }

        let(:jobs) { [MyJob.new("a"), MyJob.new("b")] }

        let(:enqueued_count) { jobs.size }

        let(:payload) do
          {
            adapter:        adapter,
            jobs:           jobs,
            enqueued_count: enqueued_count
          }
        end

        it "logs an info message with the enqueued count" do
          messages = semantic_logger_events do
            subscriber.enqueue_all(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :info,
            name:             "ActiveJob::Base",
            message:          "Enqueued jobs to Inline",
            metric:           :nil,
            payload_includes: {
              adapter:              "Inline",
              job_count:            2,
              enqueued_count:       2,
              failed_enqueue_count: 0,
              event_name:           "enqueue_all.active_job"
            }
          )
          assert_equal({"ActiveJobTest::MyJob" => 2}, messages[0].payload[:job_classes])
          assert_equal({"ActiveJobTest::MyJob" => 2}, messages[0].payload[:enqueued_classes])
        end

        describe "with partial failure" do
          let(:enqueued_count) { 1 }

          before do
            jobs[0].successfully_enqueued = true
            jobs[1].successfully_enqueued = false
          end

          it "logs an info message including the failed count" do
            messages = semantic_logger_events do
              subscriber.enqueue_all(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Failed enqueuing some jobs to Inline", messages[0].message
            assert_equal 1, messages[0].payload[:enqueued_count]
            assert_equal 1, messages[0].payload[:failed_enqueue_count]
            assert_equal 2, messages[0].payload[:job_count]
            assert_equal({"ActiveJobTest::MyJob" => 2}, messages[0].payload[:job_classes])
            assert_equal({"ActiveJobTest::MyJob" => 1}, messages[0].payload[:enqueued_classes])
          end
        end

        describe "with total failure" do
          let(:enqueued_count) { 0 }

          before do
            jobs.each { |job| job.successfully_enqueued = false }
          end

          it "logs an info message reporting all jobs failed" do
            messages = semantic_logger_events do
              subscriber.enqueue_all(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Failed enqueuing jobs to Inline", messages[0].message
            assert_equal 0, messages[0].payload[:enqueued_count]
            assert_equal 2, messages[0].payload[:failed_enqueue_count]
            assert_empty messages[0].payload[:enqueued_classes]
          end
        end
      end

      describe "#enqueue_retry" do
        let(:event_name) { "enqueue_retry.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            error:   StandardError.new("boom"),
            wait:    5
          }
        end

        it "logs an info message with the retry details" do
          messages = semantic_logger_events do
            subscriber.enqueue_retry(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:   :info,
            name:    "ActiveJob::Base",
            message: "Retrying ActiveJobTest::MyJob"
          )
          assert_instance_of StandardError, messages[0].exception
          assert_equal 5, messages[0].payload[:wait_seconds]
          assert_includes messages[0].payload, :executions
        end
      end

      describe "#retry_stopped" do
        let(:event_name) { "retry_stopped.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            error:   StandardError.new("boom")
          }
        end

        it "logs an error message" do
          messages = semantic_logger_events do
            subscriber.retry_stopped(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:   :error,
            name:    "ActiveJob::Base",
            message: "Stopped retrying ActiveJobTest::MyJob"
          )
          assert_instance_of StandardError, messages[0].exception
          assert_includes messages[0].payload, :executions
        end
      end

      describe "#discard" do
        let(:event_name) { "discard.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            error:   StandardError.new("boom")
          }
        end

        it "logs an error message" do
          messages = semantic_logger_events do
            subscriber.discard(event)
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:   :error,
            name:    "ActiveJob::Base",
            message: "Discarded ActiveJobTest::MyJob"
          )
          assert_instance_of StandardError, messages[0].exception
        end
      end

      # Each message is fixed text: it names the job's class, and the queue "to" which a job is
      # enqueued and "from" which it is performed, as Rails' do, but none of the values that Rails writes
      # into its message, which are in the payload instead.
      describe "the message of each entry" do
        let(:job_class) { "ActiveJobTest::MyJob" }

        def entry_of(method, name, extra = {})
          event = ActiveSupport::Notifications::Event.new(
            "#{name}.active_job", 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload.merge(extra)
          )
          messages = semantic_logger_events { subscriber.public_send(method, event) }

          assert_equal 1, messages.count, messages
          messages[0]
        end

        def message_of(...)
          entry_of(...).message
        end

        it "logs the gc_time of a perform in the payload, and of no entry logged before it ran" do
          [
            entry_of(:perform, "perform"),
            entry_of(:perform, "perform", exception_object: StandardError.new("boom")),
            entry_of(:perform, "perform", aborted: true)
          ].each do |entry|
            assert_kind_of Float, entry.payload[:gc_time], entry.inspect
          end

          refute entry_of(:perform_start, "perform_start").payload.key?(:gc_time)
          refute entry_of(:enqueue, "enqueue").payload.key?(:gc_time)
        end

        it "names the queue a job is enqueued to" do
          assert_equal "Enqueued #{job_class} to Inline(my_jobs)", message_of(:enqueue, "enqueue")
        end

        it "names the queue a job is scheduled to, and logs the time in the payload" do
          job.stub(:scheduled_at, Time.utc(2026, 11, 25, 20, 12, 5)) do
            entry = entry_of(:enqueue_at, "enqueue_at")

            assert_equal "Enqueued #{job_class} to Inline(my_jobs)", entry.message
            assert_equal Time.utc(2026, 11, 25, 20, 12, 5), entry.payload[:scheduled_at]
          end
        end

        it "names the queue a job failed to be enqueued to" do
          assert_equal "Failed enqueuing #{job_class} to Inline(my_jobs)",
                       message_of(:enqueue, "enqueue", exception_object: StandardError.new("boom"))
          job.stub(:scheduled_at, Time.utc(2026, 11, 25, 20, 12, 5)) do
            assert_equal "Failed enqueuing #{job_class} to Inline(my_jobs)",
                         message_of(:enqueue_at, "enqueue_at", exception_object: StandardError.new("boom"))
          end
        end

        it "names the queue a callback stopped a job from being enqueued to" do
          halted = "Failed enqueuing #{job_class} to Inline(my_jobs), " \
                   "a before_enqueue callback halted the enqueuing execution."

          assert_equal halted, message_of(:enqueue, "enqueue", aborted: true)
          job.stub(:scheduled_at, Time.utc(2026, 11, 25, 20, 12, 5)) do
            assert_equal halted, message_of(:enqueue_at, "enqueue_at", aborted: true)
          end
        end

        it "names the queue a job is performed from" do
          assert_equal "Performing #{job_class} from Inline(my_jobs)", message_of(:perform_start, "perform_start")
          assert_equal "Performed #{job_class} from Inline(my_jobs)", message_of(:perform, "perform")
          assert_equal "Error performing #{job_class} from Inline(my_jobs)",
                       message_of(:perform, "perform", exception_object: StandardError.new("boom"))
          assert_equal "Error performing #{job_class} from Inline(my_jobs): " \
                       "a before_perform callback halted the job execution",
                       message_of(:perform, "perform", aborted: true)
        end

        it "names no queue for a retry, a discard, a retry that stopped, an interrupt, or a resume" do
          error = StandardError.new("boom")

          assert_equal "Retrying #{job_class}", message_of(:enqueue_retry, "enqueue_retry", error: error, wait: 1)
          assert_equal "Stopped retrying #{job_class}", message_of(:retry_stopped, "retry_stopped", error: error)
          assert_equal "Discarded #{job_class}", message_of(:discard, "discard", error: error)
          assert_equal "Interrupted #{job_class}",
                       message_of(:interrupt, "interrupt", description: "at 'one', cursor '5'", reason: :stopping)
          assert_equal "Resuming #{job_class}", message_of(:resume, "resume", description: "at 'one', cursor '5'")
        end

        it "logs the duration of a perform as the entry's own, not in the payload" do
          [
            entry_of(:perform, "perform"),
            entry_of(:perform, "perform", exception_object: StandardError.new("boom")),
            entry_of(:perform, "perform", aborted: true)
          ].each do |entry|
            assert_in_delta 5000, entry.duration, 100, entry.inspect
            refute entry.payload.key?(:duration), entry.payload
          end
        end

        it "logs the description of an interrupt or a resume in the payload" do
          interrupted = entry_of(:interrupt, "interrupt", description: "at 'one', cursor '5'", reason: :stopping)

          assert_equal "at 'one', cursor '5'", interrupted.payload[:description]
          assert_equal :stopping, interrupted.payload[:reason]
          assert_equal "at 'one', cursor '5'",
                       entry_of(:resume, "resume", description: "at 'one', cursor '5'").payload[:description]
        end

        it "logs that a callback halted the job in the payload" do
          assert entry_of(:perform, "perform", aborted: true).payload[:aborted]
          refute entry_of(:perform, "perform").payload.key?(:aborted)
        end
      end

      describe "#enqueue_retry without an error" do
        let(:event_name) { "enqueue_retry.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            wait:    3
          }
        end

        it "logs the retry without a cause" do
          messages = semantic_logger_events do
            subscriber.enqueue_retry(event)
          end

          assert_equal 1, messages.count, messages
          assert_equal :info, messages[0].level
          assert_equal "Retrying ActiveJobTest::MyJob", messages[0].message
          assert_nil messages[0].exception
          assert_equal 3, messages[0].payload[:wait_seconds]
        end
      end

      describe "#perform with a halted callback" do
        let(:event_name) { "perform.active_job" }

        let(:payload) do
          {
            adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
            job:     job,
            aborted: true
          }
        end

        it "logs an error message reporting the halt" do
          messages = semantic_logger_events do
            subscriber.perform(event)
          end

          assert_equal 1, messages.count, messages
          assert_equal :error, messages[0].level
          assert_match(/a before_perform callback halted the job execution/, messages[0].message)
          assert_nil messages[0].exception
        end
      end

      describe "#enqueue with job.enqueue_error" do
        let(:event_name) { "enqueue.active_job" }

        it "falls back to the job's enqueue_error" do
          job.stub(:enqueue_error, StandardError.new("could not enqueue")) do
            messages = semantic_logger_events do
              subscriber.enqueue(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :error, messages[0].level
            assert_match(/Failed enqueuing ActiveJobTest::MyJob/, messages[0].message)
            assert_instance_of StandardError, messages[0].exception
            assert_equal "could not enqueue", messages[0].exception.message
          end
        end
      end

      describe "ActiveJob Continuations (Rails 8.1+)" do
        before do
          skip "Continuations require Rails 8.1+" unless Rails.version.to_f >= 8.1
        end

        unless defined?(Step)
          Step = Struct.new(:name, :cursor, :resumed) do
            def resumed?
              resumed
            end
          end
        end

        describe "#interrupt" do
          let(:event_name) { "interrupt.active_job" }

          let(:payload) do
            {
              adapter:     ActiveJob::QueueAdapters::InlineAdapter.new,
              job:         job,
              description: "at step 'one'",
              reason:      "shutdown"
            }
          end

          it "logs an info message" do
            messages = semantic_logger_events do
              subscriber.interrupt(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Interrupted ActiveJobTest::MyJob", messages[0].message
            assert_equal "shutdown", messages[0].payload[:reason]
          end
        end

        describe "#resume" do
          let(:event_name) { "resume.active_job" }

          let(:payload) do
            {
              adapter:     ActiveJob::QueueAdapters::InlineAdapter.new,
              job:         job,
              description: "from step 'one'"
            }
          end

          it "logs an info message" do
            messages = semantic_logger_events do
              subscriber.resume(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Resuming ActiveJobTest::MyJob", messages[0].message
          end
        end

        describe "#step_started" do
          let(:event_name) { "step_started.active_job" }

          let(:payload) do
            {
              adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
              job:     job,
              step:    Step.new("one", nil, false)
            }
          end

          it "logs an info message with the step name" do
            messages = semantic_logger_events do
              subscriber.step_started(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Step 'one' started for ActiveJobTest::MyJob", messages[0].message
            assert_equal "one", messages[0].payload[:step]
            refute messages[0].payload[:resumed]
          end
        end

        describe "#step_skipped" do
          let(:event_name) { "step_skipped.active_job" }

          let(:payload) do
            {
              adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
              job:     job,
              step:    Step.new("one", nil, false)
            }
          end

          it "logs an info message" do
            messages = semantic_logger_events do
              subscriber.step_skipped(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Step 'one' skipped for ActiveJobTest::MyJob", messages[0].message
            assert_equal "one", messages[0].payload[:step]
          end
        end

        describe "#step_started when resumed" do
          let(:event_name) { "step_started.active_job" }

          let(:payload) do
            {
              adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
              job:     job,
              step:    Step.new("one", "5", true)
            }
          end

          it "logs that the step resumed from its cursor" do
            messages = semantic_logger_events do
              subscriber.step_started(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Step 'one' resumed for ActiveJobTest::MyJob", messages[0].message
            assert_equal "5", messages[0].payload[:cursor]
            assert messages[0].payload[:resumed]
          end
        end

        describe "#step with exception" do
          let(:event_name) { "step.active_job" }

          let(:payload) do
            {
              adapter:          ActiveJob::QueueAdapters::InlineAdapter.new,
              job:              job,
              step:             Step.new("one", "5", true),
              exception_object: StandardError.new("boom")
            }
          end

          it "logs an error message with the cursor" do
            messages = semantic_logger_events do
              subscriber.step(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :error, messages[0].level
            assert_equal "Error during step 'one' for ActiveJobTest::MyJob", messages[0].message
            assert_equal "5", messages[0].payload[:cursor]
            assert_kind_of Float, messages[0].payload[:gc_time]
            assert_in_delta 5000, messages[0].duration, 100
            assert_instance_of StandardError, messages[0].exception
          end
        end

        describe "#step when interrupted" do
          let(:event_name) { "step.active_job" }

          let(:payload) do
            {
              adapter:     ActiveJob::QueueAdapters::InlineAdapter.new,
              job:         job,
              step:        Step.new("one", "5", true),
              interrupted: true
            }
          end

          it "logs an info message reporting the interruption" do
            messages = semantic_logger_events do
              subscriber.step(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Step 'one' interrupted for ActiveJobTest::MyJob", messages[0].message
            assert_nil messages[0].exception
            assert_equal "5", messages[0].payload[:cursor]
            assert messages[0].payload[:interrupted]
            assert_kind_of Float, messages[0].payload[:gc_time]
            assert_in_delta 5000, messages[0].duration, 100
          end
        end

        describe "#step when completed" do
          let(:event_name) { "step.active_job" }

          let(:payload) do
            {
              adapter: ActiveJob::QueueAdapters::InlineAdapter.new,
              job:     job,
              step:    Step.new("one", "5", true)
            }
          end

          it "logs an info message reporting completion" do
            messages = semantic_logger_events do
              subscriber.step(event)
            end

            assert_equal 1, messages.count, messages
            assert_equal :info, messages[0].level
            assert_equal "Step 'one' completed for ActiveJobTest::MyJob", messages[0].message
            assert_in_delta 5000, messages[0].duration, 100
            assert_kind_of Float, messages[0].payload[:gc_time]
            refute messages[0].payload.key?(:duration), messages[0].payload
            refute messages[0].payload.key?(:interrupted), messages[0].payload
          end
        end
      end

      describe ".backtrace_cleaner" do
        it "is the application's backtrace cleaner" do
          assert_same Rails.backtrace_cleaner, RailsSemanticLogger::ActiveJob::LogSubscriber.backtrace_cleaner
        end
      end

      describe "verbose_enqueue_logs" do
        # Call sites are off at :info and :error, so that only verbose_enqueue_logs records them, as
        # it does outside development.
        before do
          @verbose_enqueue_logs           = ActiveJob.verbose_enqueue_logs
          @call_site_level                = SemanticLogger.call_site_level
          ActiveJob.verbose_enqueue_logs  = true
          SemanticLogger.call_site_level  = :fatal
          # The application's cleaner has no silencers in these tests (see test_helper.rb), and none at
          # all when BACKTRACE is set. This one keeps only this file's frames, so that the call site is
          # the line in this file that enqueued the job.
          subscriber.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
            cleaner.remove_filters!
            cleaner.add_silencer { |line| !line.start_with?("#{__FILE__}:") }
          end
        end

        after do
          ActiveJob.verbose_enqueue_logs = @verbose_enqueue_logs
          SemanticLogger.call_site_level = @call_site_level
        end

        def new_event(name, payload)
          ActiveSupport::Notifications::Event.new(name, 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload)
        end

        # The entry records the line as its call site, rather than a source in its payload.
        def assert_call_site(line, message)
          assert_equal [__FILE__, line], [message.call_site&.path, message.call_site&.line], message.inspect
          refute message.payload.key?(:source), message.payload
        end

        it "logs the code that enqueued the job as the call site of an enqueue" do
          line     = __LINE__ + 1
          messages = semantic_logger_events { subscriber.enqueue(event) }

          assert_equal 1, messages.count, messages
          assert_call_site line, messages[0]
        end

        it "logs the code that enqueued the job as the call site of an enqueue_at" do
          event    = new_event("enqueue_at.active_job", payload)
          line     = __LINE__ + 2
          messages = job.stub(:scheduled_at, Time.zone.now.to_i) do
            semantic_logger_events { subscriber.enqueue_at(event) }
          end

          assert_equal 1, messages.count, messages
          assert_call_site line, messages[0]
        end

        it "logs the code that enqueued the jobs as the call site of an enqueue_all" do
          event = new_event(
            "enqueue_all.active_job",
            {adapter: ActiveJob::QueueAdapters::InlineAdapter.new, jobs: [MyJob.new("a")], enqueued_count: 1}
          )
          line     = __LINE__ + 1
          messages = semantic_logger_events { subscriber.enqueue_all(event) }

          assert_equal 1, messages.count, messages
          assert_call_site line, messages[0]
        end

        it "logs the call site of a halted enqueue" do
          aborted  = new_event("enqueue.active_job", payload.merge(aborted: true))
          line     = __LINE__ + 1
          messages = semantic_logger_events { subscriber.enqueue(aborted) }

          assert_equal 1, messages.count, messages
          assert_call_site line, messages[0]
        end

        it "logs the call site of an enqueue that failed with an error" do
          failed   = new_event("enqueue.active_job", payload.merge(exception_object: StandardError.new("boom")))
          line     = __LINE__ + 1
          messages = semantic_logger_events { subscriber.enqueue(failed) }

          assert_equal 1, messages.count, messages
          assert_equal :error, messages[0].level
          assert_call_site line, messages[0]
        end

        # As for a job performed inline, such as with perform_now. A worker's call stack has no
        # application frame outside the job, so its perform_start and perform entries get the job's
        # #perform.
        it "logs the code that performed the job inline as the call site of a perform" do
          started  = new_event("perform_start.active_job", payload)
          line     = __LINE__ + 1
          messages = semantic_logger_events { subscriber.perform_start(started) }

          assert_equal 1, messages.count, messages
          assert_call_site line, messages[0]
        end

        describe "when the logger would not log the entry" do
          # Counts the frames the cleaner looks at while the block runs.
          def frames_cleaned
            frames = 0
            subscriber.backtrace_cleaner.add_silencer do
              frames += 1
              false
            end
            yield
            frames
          end

          let(:failed) { new_event("enqueue.active_job", payload.merge(exception_object: StandardError.new("boom"))) }

          it "does not look for the call site of an info entry" do
            frames = frames_cleaned do
              ActiveJob::Base.logger.stub(:info?, false) { subscriber.enqueue(event) }
            end

            assert_equal 0, frames
          end

          it "does not look for the call site of an enqueue_all" do
            event  = new_event(
              "enqueue_all.active_job",
              {adapter: ActiveJob::QueueAdapters::InlineAdapter.new, jobs: [MyJob.new("a")], enqueued_count: 1}
            )
            frames = frames_cleaned do
              ActiveJob::Base.logger.stub(:info?, false) { subscriber.enqueue_all(event) }
            end

            assert_equal 0, frames
          end

          it "does not look for the call site of an error entry" do
            frames = frames_cleaned do
              ActiveJob::Base.logger.stub(:error?, false) { subscriber.enqueue(failed) }
            end

            assert_equal 0, frames
          end

          it "still logs the call site of an error entry when only info is off" do
            line     = __LINE__ + 2
            messages = ActiveJob::Base.logger.stub(:info?, false) do
              semantic_logger_events { subscriber.enqueue(failed) }
            end

            assert_equal 1, messages.count, messages
            assert_call_site line, messages[0]
          end
        end

        it "records no call site when it is off" do
          ActiveJob.verbose_enqueue_logs = false

          messages = semantic_logger_events { subscriber.enqueue(event) }

          assert_equal 1, messages.count, messages
          assert_nil messages[0].call_site
        end
      end

      describe "ActiveJob::Logging::LogSubscriber::EventFormatter" do
        let(:formatter) do
          RailsSemanticLogger::ActiveJob::LogSubscriber::EventFormatter.new(event: event)
        end

        let(:event_name) { "perform.active_job" }

        describe "#payload" do
          specify do
            assert_equal("perform.active_job", formatter.payload[:event_name])
            assert_equal("Inline", formatter.payload[:adapter])
            assert_equal("my_jobs", formatter.payload[:queue])
            assert_kind_of(String, formatter.payload[:job_id])
            refute_includes formatter.payload, :duration
            refute_includes formatter.payload, :aborted
          end

          describe "scheduled_at" do
            it "is omitted when the job is not scheduled" do
              refute_includes formatter.payload, :scheduled_at
            end

            it "is included when the job is scheduled" do
              job.stub(:scheduled_at, Time.zone.now.to_i) do
                assert_kind_of Time, formatter.payload[:scheduled_at]
              end
            end

            # The time that Active Job computes from a wait, such as `wait: 1.second`, can have a
            # Rational fraction of a second, which Time#inspect prints as such.
            it "is to the nanosecond, as Active Job serializes it, so that a text log prints a decimal" do
              time = Time.at(1_795_637_539.369309253).utc
              job.stub(:scheduled_at, time) do
                scheduled_at = formatter.payload[:scheduled_at]

                assert_equal Time.iso8601(time.iso8601(9)), scheduled_at
                assert_match(/\A2026-11-25 \d\d:\d\d:\d\d\.\d{1,9} UTC\z/, scheduled_at.inspect)
              end
            end
          end

          describe "enqueued_at" do
            it "is omitted when blank" do
              refute_includes formatter.payload, :enqueued_at
            end

            it "is included when present" do
              job.stub(:enqueued_at, Time.zone.now.utc.iso8601) do
                assert formatter.payload[:enqueued_at]
              end
            end
          end

          describe "Show arguments in log" do
            let(:job) do
              MyJob.new(TestModel.new, 1, "string", foo: "bar")
            end

            specify do
              assert_equal("ActiveJobTest::MyJob", formatter.payload[:job_class])
              assert_equal('["gid://dummy/ActiveJobTest::TestModel/15",1,"string",{"foo":"bar"}]',
                           formatter.payload[:arguments])
            end
          end

          describe "Hide arguments from log" do
            let(:job) do
              SensitiveJob.new(TestModel.new, 1, "string", foo: "bar")
            end

            specify do
              assert_equal("ActiveJobTest::SensitiveJob", formatter.payload[:job_class])
              refute_includes formatter.payload, :arguments
            end
          end
        end

        describe "#job_class" do
          specify do
            assert_equal "ActiveJobTest::MyJob", formatter.job_class
          end
        end

        describe "#queue_name" do
          specify do
            assert_equal("Inline(my_jobs)", formatter.queue_name)
          end
        end
      end
    end
  end
end
