require_relative "../test_helper"

module Metrics
  class ActiveJobTest < Minitest::Test
    class ReportJob < ::ActiveJob::Base
      self.queue_adapter = :test
      queue_as :reports

      def perform(fail: false)
        raise ArgumentError, "boom" if fail
      end
    end

    class RetriedJob < ::ActiveJob::Base
      self.queue_adapter = :test
      queue_as :reports
      retry_on ArgumentError, attempts: 2, wait: 0

      def perform
        raise ArgumentError, "boom"
      end
    end

    # Active Job interrupts it before its isolated step, and enqueues it again, to resume there.
    if defined?(::ActiveJob::Continuable)
      class ImportJob < ::ActiveJob::Base
        include ::ActiveJob::Continuable

        self.queue_adapter = :test
        queue_as :reports

        def perform
          step(:read) { nil }
          step(:store, isolated: true) { nil }
        end
      end
    end

    describe RailsSemanticLogger::Metrics::ActiveJob do
      it "records through the logger of Active Job, whose name is the meter" do
        assert_equal "ActiveJob::Base", RailsSemanticLogger::Metrics::ActiveJob.logger.name
      end

      let(:job_dimensions) do
        {
          "messaging.system.name"      => "active_job",
          "messaging.destination.name" => "reports",
          "rails.active_job.job.class" => "Metrics::ActiveJobTest::ReportJob"
        }
      end

      def sent_dimensions(operation, error_type = nil)
        dimensions = job_dimensions.merge("messaging.operation.name" => operation)
        error_type ? dimensions.merge("error.type" => error_type) : dimensions
      end

      # The value and dimensions of each count of sent messages.
      def sent(metrics)
        metrics.select { |metric| metric.name == "messaging.client.sent.messages" }.
          map { |metric| [metric.value, metric.dimensions] }
      end

      describe "enqueuing" do
        it "counts the job as sent and times the enqueue" do
          metrics = semantic_logger_metrics { ReportJob.perform_later }

          assert_metric(metrics, name: "messaging.client.sent.messages", kind: :counter, value: 1, unit: "{message}",
                                 dimensions: job_dimensions.merge("messaging.operation.name" => "enqueue"))
          assert_metric(
            metrics,
            name:       "messaging.client.operation.duration",
            kind:       :histogram,
            unit:       "s",
            dimensions: job_dimensions.merge(
              "messaging.operation.name"      => "enqueue",
              "messaging.operation.type"      => "send",
              "rails.active_job.adapter.name" => "Test"
            )
          )
        end

        it "names a scheduled enqueue enqueue_at" do
          metrics = semantic_logger_metrics { ReportJob.set(wait: 1.minute).perform_later }

          metric = assert_metric(metrics, name: "messaging.client.operation.duration")

          assert_equal "enqueue_at", metric.dimensions["messaging.operation.name"]
          assert_metric(metrics, name: "messaging.client.sent.messages", value: 1,
                                 dimensions: job_dimensions.merge("messaging.operation.name" => "enqueue_at"))
        end

        it "counts a job that raised as it was enqueued, with its error.type" do
          metrics = semantic_logger_metrics do
            ReportJob.queue_adapter.stub(:enqueue, ->(_job) { raise IOError, "down" }) do
              assert_raises(IOError) { ReportJob.perform_later }
            end
          end

          assert_equal [[1, sent_dimensions("enqueue", "IOError")]], sent(metrics)
        end

        it "counts a job that the adapter refused, with the error.type of its enqueue_error" do
          metrics = semantic_logger_metrics do
            ReportJob.queue_adapter.stub(:enqueue, ->(_job) { raise ActiveJob::EnqueueError, "full" }) do
              ReportJob.perform_later
            end
          end

          assert_equal [[1, sent_dimensions("enqueue", "ActiveJob::EnqueueError")]], sent(metrics)
        end

        it "counts a job as sent when a callback raised once it was enqueued" do
          raising = Class.new(ReportJob) { after_enqueue { raise ArgumentError, "after" } }
          metrics = semantic_logger_metrics { assert_raises(ArgumentError) { raising.perform_later } }

          assert_equal([[1, sent_dimensions("enqueue").merge("rails.active_job.job.class" => "_OTHER")]], sent(metrics))
          assert_equal "ArgumentError",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end

        it "does not count a job that a callback skipped, which was never sent" do
          skipped = Class.new(ReportJob) { around_enqueue { |_job, _block| nil } }

          assert_empty(sent(semantic_logger_metrics { skipped.perform_later }))
        end

        it "does not count a halted job that keeps the enqueue_error of an earlier attempt" do
          halted = Class.new(ReportJob) do
            before_enqueue do |job|
              job.enqueue_error = ActiveJob::EnqueueError.new("earlier")
              throw :abort
            end
          end
          metrics = semantic_logger_metrics { halted.perform_later }

          assert_empty sent(metrics)
          assert_equal "aborted",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end

        it "does not count a job that a callback halted, which was never sent" do
          halted = Class.new(ReportJob) { before_enqueue { throw :abort } }
          metrics = semantic_logger_metrics { halted.perform_later }

          assert_empty sent(metrics)
          assert_equal "aborted",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end
      end

      describe "performing" do
        it "records how long the job ran" do
          metrics = semantic_logger_metrics { ReportJob.perform_now }

          assert_metric(
            metrics,
            name:       "messaging.process.duration",
            kind:       :histogram,
            unit:       "s",
            dimensions: job_dimensions.merge("messaging.operation.name" => "process")
          )
        end

        it "records a job of an anonymous class as _OTHER" do
          metrics = semantic_logger_metrics { Class.new(ReportJob).perform_now }

          metric = assert_metric(metrics, name: "messaging.process.duration")

          assert_equal "_OTHER", metric.dimensions["rails.active_job.job.class"]
        end

        it "records the exception class of a job that raised" do
          metrics = semantic_logger_metrics do
            assert_raises(ArgumentError) { ReportJob.perform_now(fail: true) }
          end

          metric = assert_metric(metrics, name: "messaging.process.duration")

          assert_equal "ArgumentError", metric.dimensions["error.type"]
        end

        it "records how long the job waited in its queue" do
          job             = ReportJob.new
          job.enqueued_at = 60.seconds.ago

          metrics = semantic_logger_metrics { job.perform_now }

          latency = assert_metric(metrics, name: "rails.active_job.queue.duration", kind: :histogram,
dimensions: job_dimensions)

          assert_in_delta 60, latency.value, 5
        end

        it "records the queue duration from when a scheduled job was due" do
          job              = ReportJob.new
          job.enqueued_at  = 10.minutes.ago
          job.scheduled_at = 60.seconds.ago

          latency = assert_metric(semantic_logger_metrics { job.perform_now }, name: "rails.active_job.queue.duration")

          assert_in_delta 60, latency.value, 5
        end

        it "records the queue duration from when a job that ran as scheduled was enqueued again" do
          job              = ReportJob.new
          job.scheduled_at = 2.hours.ago
          job.enqueued_at  = 60.seconds.ago

          latency = assert_metric(semantic_logger_metrics { job.perform_now }, name: "rails.active_job.queue.duration")

          assert_in_delta 60, latency.value, 5
        end

        it "records no queue duration for a job performed at once with a wait" do
          metrics = semantic_logger_metrics { ReportJob.set(wait_until: Date.tomorrow).perform_now }

          assert_empty(metrics.select { |metric| metric.name == "rails.active_job.queue.duration" })
        end

        it "records no queue duration for a job that was never enqueued" do
          metrics = semantic_logger_metrics { ReportJob.perform_now }

          assert_empty(metrics.select { |metric| metric.name == "rails.active_job.queue.duration" })
        end
      end

      describe "enqueue_all" do
        let(:subscriber) { RailsSemanticLogger::Metrics::ActiveJob.new }
        let(:jobs) { [ReportJob.new, ReportJob.new] }

        def record(payload)
          event = ActiveSupport::Notifications::Event.new("enqueue_all.active_job", Time.now, Time.now, "1", payload)
          semantic_logger_metrics { subscriber.enqueue_all(event) }
        end

        it "counts every job when an adapter enqueued them all without marking them, as Sidekiq's does" do
          metrics = record(jobs: jobs, enqueued_count: 2)

          assert_equal [[2, sent_dimensions("enqueue_all")]], sent(metrics)
          duration = assert_metric(metrics, name: "messaging.client.operation.duration")

          refute duration.dimensions.key?("error.type")
        end

        it "counts the jobs marked as enqueued, and the others as failed" do
          jobs.first.successfully_enqueued = true
          metrics = record(jobs: jobs, enqueued_count: 1)

          assert_equal [[1, sent_dimensions("enqueue_all")], [1, sent_dimensions("enqueue_all", "failed")]],
                       sent(metrics)
          assert_equal "partial",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end

        it "counts a failed job with the error.type of its own enqueue_error" do
          jobs.first.successfully_enqueued = true
          jobs.last.enqueue_error = ActiveJob::EnqueueError.new("full")

          assert_equal [[1, sent_dimensions("enqueue_all")],
                        [1, sent_dimensions("enqueue_all", "ActiveJob::EnqueueError")]],
                       sent(record(jobs: jobs, enqueued_count: 1))
        end

        it "counts as failed the jobs with an enqueue_error when an adapter marked none as enqueued" do
          jobs.first.enqueue_error = ActiveJob::EnqueueError.new("full")

          assert_equal [[1, sent_dimensions("enqueue_all")],
                        [1, sent_dimensions("enqueue_all", "ActiveJob::EnqueueError")]],
                       sent(record(jobs: jobs, enqueued_count: 1))
        end

        it "counts by the system alone when jobs of several classes failed and which ones is not known" do
          system = {"messaging.system.name" => "active_job", "messaging.operation.name" => "enqueue_all"}

          assert_equal [[2, system], [1, system.merge("error.type" => "failed")]],
                       sent(record(jobs: jobs + [Class.new(ReportJob).new], enqueued_count: 2))
        end

        it "counts the enqueued and the failed jobs when an adapter marked none of those it enqueued" do
          metrics = record(jobs: jobs, enqueued_count: 1)

          assert_equal [[1, sent_dimensions("enqueue_all")], [1, sent_dimensions("enqueue_all", "failed")]],
                       sent(metrics)
          assert_equal "partial",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end

        it "counts the adapter's count when a job keeps the mark of an earlier enqueue" do
          jobs.first.successfully_enqueued = true
          metrics = record(jobs: jobs + [ReportJob.new], enqueued_count: 2)

          assert_equal [[2, sent_dimensions("enqueue_all")], [1, sent_dimensions("enqueue_all", "failed")]],
                       sent(metrics)
        end

        it "records failed when no job was enqueued" do
          metrics = record(jobs: jobs, enqueued_count: 0)

          assert_equal [[2, sent_dimensions("enqueue_all", "failed")]], sent(metrics)
          assert_equal "failed",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end

        it "records the exception class when enqueuing raised" do
          metrics = record(jobs: jobs, exception_object: IOError.new("down"))

          assert_equal [[2, sent_dimensions("enqueue_all", "IOError")]], sent(metrics)
          assert_equal "IOError",
                       assert_metric(metrics, name: "messaging.client.operation.duration").dimensions["error.type"]
        end
      end

      describe "a continuation step" do
        let(:subscriber) { RailsSemanticLogger::Metrics::ActiveJob.new }
        let(:step) { Struct.new(:name).new(:process_rows) }

        def record(payload)
          event = ActiveSupport::Notifications::Event.new("step.active_job", Time.now, Time.now, "1",
                                                          {job: ReportJob.new, step: step}.merge(payload))
          semantic_logger_metrics { subscriber.step(event) }
        end

        it "records an interrupted step as interrupted, not as an error" do
          metric = assert_metric(record(interrupted: true, exception_object: RuntimeError.new("interrupt")),
                                 name: "rails.active_job.step.duration")

          assert metric.dimensions["rails.active_job.step.interrupted"]
          refute metric.dimensions.key?("error.type")
        end

        it "records the error.type of a step that raised" do
          metric = assert_metric(record(interrupted: false, exception_object: ArgumentError.new("boom")),
                                 name: "rails.active_job.step.duration")

          refute metric.dimensions["rails.active_job.step.interrupted"]
          assert_equal "ArgumentError", metric.dimensions["error.type"]
          assert_equal "process_rows", metric.dimensions["rails.active_job.step.name"]
        end
      end

      it "counts retries, exhausted retries and discards by job and error" do
        job        = ReportJob.new
        error      = ArgumentError.new("boom")
        subscriber = RailsSemanticLogger::Metrics::ActiveJob.new
        expected   = job_dimensions.merge("error.type" => "ArgumentError")

        {enqueue_retry: "rails.active_job.retries", retry_stopped: "rails.active_job.exhausted_retries",
discard: "rails.active_job.discards"}.each do |event, name|
          notification = ActiveSupport::Notifications::Event.new("#{event}.active_job", Time.now, Time.now, "1",
                                                                 {job: job, error: error})
          metrics = semantic_logger_metrics { subscriber.public_send(event, notification) }

          assert_metric(metrics, name: name, kind: :counter, value: 1, dimensions: expected)
        end
      end

      it "counts no retry for a job enqueued again without an error, as a continuation is" do
        event = ActiveSupport::Notifications::Event.new("enqueue_retry.active_job", Time.now, Time.now, "1",
                                                        {job: ReportJob.new, wait: 5})

        assert_empty(semantic_logger_metrics { RailsSemanticLogger::Metrics::ActiveJob.new.enqueue_retry(event) })
      end

      it "counts the retry that retry_on enqueued, with its error.type" do
        metrics  = semantic_logger_metrics { RetriedJob.perform_now }
        expected = job_dimensions.merge("rails.active_job.job.class" => "Metrics::ActiveJobTest::RetriedJob",
                                        "error.type"                 => "ArgumentError")

        assert_metric(metrics, name: "rails.active_job.retries", kind: :counter, value: 1, dimensions: expected)
      end

      it "counts no retry when Active Job enqueues an interrupted continuation again" do
        skip "ActiveJob::Continuable is from Rails 8.1" unless defined?(ImportJob)

        metrics = semantic_logger_metrics { ImportJob.perform_now }

        assert_metric(metrics, name: "rails.active_job.interrupts", kind: :counter, value: 1)
        assert_empty(metrics.select { |metric| metric.name == "rails.active_job.retries" })
      end
    end
  end
end
