require_relative "test_helper"
require "delayed_job_active_record"

# Delayed Job jobs, which Delayed Job serializes as YAML, so they are top level classes.
class DelayedSimpleJob
  def perform
    SemanticLogger["DelayedSimpleJob"].info("Working")
  end
end

class DelayedBadJob
  def perform
    raise ArgumentError, "This is a bad job"
  end
end

class DelayedHopelessJob
  def perform
    raise ArgumentError, "This job never works"
  end

  def max_attempts
    1
  end
end

class DelayedFailureHookJob
  def perform
    raise ArgumentError, "This job never works"
  end

  def max_attempts
    1
  end

  def failure(_job)
    raise "The failure hook failed"
  end
end

class DelayedMailer
  def self.deliver_welcome
    SemanticLogger["DelayedMailer"].info("Delivering")
  end
end

# An object with a `job_data` attribute, as a record could have, whose methods Delayed Job runs.
class DelayedRecordWithJobData
  def job_data
    {"job_class" => "NotThisJob", "job_id" => "not-this-id"}
  end

  def process
    SemanticLogger["DelayedRecordWithJobData"].info("Processing")
  end
end

class DelayedActiveJob < ActiveJob::Base
  def perform
    logger.info("Working")
  end
end

class DelayedJobTest < Minitest::Test
  describe "Delayed Job" do
    let(:worker) { Delayed::Worker.new }

    # Only the entries of Delayed Job, and of the jobs, not the SQL that Delayed Job runs.
    let(:names) { %w[Delayed::Worker DelayedSimpleJob DelayedMailer ActiveJob::Base] }

    before do
      Delayed::Job.delete_all
    end

    after do
      Delayed::Job.delete_all
    end

    def work_off
      semantic_logger_events { worker.work_off }.select { |event| names.include?(event.name) }
    end

    describe "engine" do
      it "replaces Delayed Job's logger by default" do
        assert RailsSemanticLogger::Options.new.replace_delayed_job_logger
      end

      it "replaces the worker's logger" do
        assert_kind_of SemanticLogger::Logger, Delayed::Worker.logger
        assert_equal "Delayed::Worker", Delayed::Worker.logger.name
      end

      it "adds the plugin to the worker's lifecycle" do
        assert_includes Delayed::Worker.plugins, RailsSemanticLogger::DelayedJob::Plugin
      end

      it "prepends the worker's messages" do
        assert_includes Delayed::Worker.ancestors, RailsSemanticLogger::DelayedJob::Worker
      end
    end

    describe "a job that completes" do
      it "logs its start and its completion, with the named tags of the job" do
        job      = Delayed::Job.enqueue(DelayedSimpleJob.new, queue: "default")
        messages = work_off

        assert_equal 3, messages.count, -> { messages.collect(&:to_h).ai }
        named_tags = {job_class: "DelayedSimpleJob", job_id: job.id.to_s, queue: "default"}

        assert_semantic_logger_event(
          messages[0],
          level:      :info,
          name:       "Delayed::Worker",
          message:    "Start #perform",
          payload:    :nil,
          named_tags: named_tags
        )
        assert_semantic_logger_event(
          messages[1],
          level:      :info,
          name:       "DelayedSimpleJob",
          message:    "Working",
          named_tags: named_tags
        )
        assert_semantic_logger_event(
          messages[2],
          level:      :info,
          name:       "Delayed::Worker",
          message:    "Completed #perform",
          payload:    {gc_time: messages[2].payload[:gc_time]},
          exception:  :nil,
          named_tags: named_tags
        )
        assert_kind_of Float, messages[2].duration
        assert_kind_of Float, messages[2].payload[:gc_time]
        assert_equal 0, Delayed::Job.count
      end

      it "has no queue tag for a job without a queue" do
        job      = Delayed::Job.enqueue(DelayedSimpleJob.new)
        messages = work_off

        assert_equal({job_class: "DelayedSimpleJob", job_id: job.id.to_s}, messages.first.named_tags)
      end

      it "logs at the worker's default log level" do
        Delayed::Worker.default_log_level = "debug"
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        messages = work_off

        assert_equal %i[debug info debug], messages.map(&:level)
      ensure
        Delayed::Worker.default_log_level = Delayed::Worker::DEFAULT_LOG_LEVEL
      end

      it "names a method that Delayed Job runs by its class and method" do
        DelayedMailer.delay.deliver_welcome
        messages = work_off

        assert_equal 3, messages.count, -> { messages.collect(&:to_h).ai }
        messages.each { |message| assert_equal "DelayedMailer.deliver_welcome", message.named_tags[:job_class] }
      end

      it "names a method of an object with a job_data attribute by its object, not as an Active Job job" do
        job      = DelayedRecordWithJobData.new.delay.process
        messages = work_off

        assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
        assert_equal "DelayedRecordWithJobData#process", messages[0].named_tags[:job_class]
        assert_equal job.id.to_s, messages[0].named_tags[:job_id]
        refute messages[0].named_tags.key?(:provider_job_id)
      end

      it "leaves out the class of a job whose payload fails to load, and leaves the run to the worker" do
        job        = Delayed::Job.enqueue(DelayedSimpleJob.new)
        job_logger = RailsSemanticLogger::DelayedJob::JobLogger.new(worker, job)

        job.stub(:payload_object, -> { raise ActiveRecord::ConnectionNotEstablished, "lost" }) do
          assert_equal({job_id: job.id.to_s}, job_logger.send(:tags))
        end
      end

      it "writes none of the worker's text about the job" do
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        messages = work_off

        assert_empty(messages.select { |message| message.message.to_s.include?("RUNNING") })
        assert_empty(messages.select { |message| message.message.to_s.include?("COMPLETED") })
      end
    end

    describe "a job that fails" do
      it "logs the exception of the attempt, and reschedules the job" do
        job      = Delayed::Job.enqueue(DelayedBadJob.new, queue: "default")
        messages = work_off

        assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
        named_tags = {job_class: "DelayedBadJob", job_id: job.id.to_s, queue: "default"}

        assert_semantic_logger_event(messages[0], message: "Start #perform", named_tags: named_tags)
        assert_semantic_logger_event(
          messages[1],
          level:              :error,
          name:               "Delayed::Worker",
          message:            "Completed #perform",
          payload:            {attempts: 1, gc_time: messages[1].payload[:gc_time]},
          named_tags:         named_tags,
          exception:          ArgumentError,
          exception_includes: {message: "This is a bad job"}
        )
        assert_kind_of Float, messages[1].duration
        assert_equal 1, Delayed::Job.find(job.id).attempts
      end

      it "logs the end of a run that raises, as when the worker cannot reschedule the job" do
        Delayed::Job.enqueue(DelayedBadJob.new)
        messages = semantic_logger_events do
          worker.stub(:reschedule, ->(*) { raise IOError, "lost connection" }) do
            assert_raises(IOError) { worker.work_off }
          end
        end
        messages = messages.select { |event| names.include?(event.name) }

        assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
        assert_semantic_logger_event(
          messages[1],
          level:              :error,
          message:            "Completed #perform",
          exception:          ArgumentError,
          exception_includes: {message: "This is a bad job"}
        )
      end

      it "logs that Delayed Job gave up on a job that failed as many times as it may" do
        job      = Delayed::Job.enqueue(DelayedHopelessJob.new)
        messages = work_off

        assert_equal 3, messages.count, -> { messages.collect(&:to_h).ai }
        named_tags = {job_class: "DelayedHopelessJob", job_id: job.id.to_s}

        assert_semantic_logger_event(
          messages[1],
          level:      :error,
          message:    "Completed #perform",
          payload:    {attempts: 1, gc_time: messages[1].payload[:gc_time]},
          named_tags: named_tags,
          exception:  ArgumentError
        )
        assert_semantic_logger_event(
          messages[2],
          level:      :error,
          name:       "Delayed::Worker",
          message:    "Failed permanently",
          payload:    {attempts: 1},
          exception:  :nil,
          named_tags: named_tags
        )
        assert_equal 0, Delayed::Job.count
      end

      it "logs the exception of a failure hook that raises as one entry, and still fails the job" do
        job      = Delayed::Job.enqueue(DelayedFailureHookJob.new)
        messages = work_off

        assert_equal ["Start #perform", "Error when running failure callback", "Completed #perform",
                      "Failed permanently"],
                     messages.map(&:message), -> { messages.collect(&:to_h).ai }
        assert_semantic_logger_event(
          messages[1],
          level:              :error,
          name:               "Delayed::Worker",
          message:            "Error when running failure callback",
          payload:            {worker: worker.name},
          named_tags:         {job_class: "DelayedFailureHookJob", job_id: job.id.to_s},
          exception:          RuntimeError,
          exception_includes: {message: "The failure hook failed"}
        )
        assert_equal 0, Delayed::Job.count
      end

      it "logs a job whose payload cannot be loaded, with the class that its handler names" do
        job      = Delayed::Job.create!(handler: "--- !ruby/object:DelayedMissingJob {}\n")
        messages = work_off

        assert_equal 3, messages.count, -> { messages.collect(&:to_h).ai }
        named_tags = {job_class: "DelayedMissingJob", job_id: job.id.to_s}

        assert_semantic_logger_event(messages[0], message: "Start #perform", named_tags: named_tags)
        assert_semantic_logger_event(
          messages[1],
          level:      :error,
          message:    "Completed #perform",
          named_tags: named_tags,
          exception:  Delayed::DeserializationError
        )
        assert_semantic_logger_event(messages[2], level: :error, message: "Failed permanently", named_tags: named_tags)
      end
    end

    describe "a job that Active Job wraps" do
      before do
        @adapter = DelayedActiveJob.queue_adapter
        DelayedActiveJob.queue_adapter = :delayed_job
      end

      after do
        DelayedActiveJob.queue_adapter = @adapter
      end

      it "tags every entry with the Active Job class and id, and the Delayed Job id as provider_job_id" do
        active_job = DelayedActiveJob.perform_later
        messages   = work_off
        named_tags = {
          job_class:       "DelayedActiveJob",
          job_id:          active_job.job_id,
          provider_job_id: active_job.provider_job_id.to_s,
          queue:           "default"
        }

        assert_semantic_logger_event(messages.first, message: "Start #perform", named_tags: named_tags)
        assert_semantic_logger_event(messages.last, message: "Completed #perform", named_tags: named_tags)

        # Active Job's own entries, and the job's, inside the job's tags, which Active Job repeats.
        assert_equal ["Start #perform", "Performing DelayedActiveJob from DelayedJob(default)", "Working",
                      "Performed DelayedActiveJob from DelayedJob(default)", "Completed #perform"],
                     messages.map(&:message), -> { messages.collect(&:to_h).ai }
        messages.each { |message| assert_equal named_tags, message.named_tags.slice(*named_tags.keys) }
      end

      it "names the Delayed Job id in Active Job's enqueue entry as a String, as it names Sidekiq's" do
        active_job = nil
        messages   = semantic_logger_events { active_job = DelayedActiveJob.perform_later }
        enqueued   = messages.find { |message| message.message.start_with?("Enqueued DelayedActiveJob") }

        assert_kind_of Integer, active_job.provider_job_id
        assert_equal active_job.provider_job_id.to_s, enqueued.payload[:provider_job_id]
      end
    end

    describe "the worker's messages" do
      it "logs its text alone, with the worker's name in the payload" do
        messages = semantic_logger_events { worker.say("Starting job worker") }

        assert_equal 1, messages.count
        assert_semantic_logger_event(
          messages[0],
          level:   :info,
          name:    "Delayed::Worker",
          message: "Starting job worker",
          payload: {worker: worker.name}
        )
      end

      it "logs at a Logger level" do
        messages = semantic_logger_events { worker.say("Exiting...", Logger::WARN) }

        assert_semantic_logger_event(messages[0], level: :warn, message: "Exiting...")
      end

      it "logs the summary of a batch of jobs with its counts in the payload, and its duration" do
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        Delayed::Job.enqueue(DelayedBadJob.new)
        worker.work_off
        messages = semantic_logger_events { worker.say("2 jobs processed at 12.3456 j/s, 1 failed") }

        assert_semantic_logger_event(
          messages[0],
          level:   :info,
          message: "Jobs processed",
          payload: {worker: worker.name, processed_jobs: 2, failed_jobs: 1}
        )
        assert_kind_of Float, messages[0].duration
      end

      it "logs the summary of each batch, and the end of a worker that exits once no job is left" do
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        Delayed::Worker.exit_on_complete = true
        term     = trap("TERM", "DEFAULT")
        int      = trap("INT", "DEFAULT")
        messages = semantic_logger_events { worker.start }.select { |event| event.name == "Delayed::Worker" }

        assert_equal(
          ["Starting job worker", "Start #perform", "Completed #perform", "Jobs processed",
           "No more jobs available. Exiting"],
          messages.map(&:message)
        )
        assert_equal({worker: worker.name, processed_jobs: 1, failed_jobs: 0}, messages[3].payload)
      ensure
        Delayed::Worker.exit_on_complete = nil
        trap("TERM", term)
        trap("INT", int)
      end

      it "adds the server appenders when the worker writes to stdout, as rake jobs:work does" do
        Delayed::Worker.exit_on_complete = true
        added = 0
        term  = trap("TERM", "DEFAULT")
        int   = trap("INT", "DEFAULT")
        RailsSemanticLogger.stub(:add_server_appenders, -> { added += 1 }) do
          Delayed::Worker.new.start
          Delayed::Worker.new(quiet: nil).start
        end

        assert_equal 1, added
      ensure
        Delayed::Worker.exit_on_complete = nil
        trap("TERM", term)
        trap("INT", int)
      end

      it "logs the exception of a reservation that fails as one entry, at the worker's default log level" do
        error    = IOError.new("lost connection")
        messages = semantic_logger_events do
          Delayed::Job.stub(:reserve, ->(*) { raise error }) do
            assert_equal [0, 0], worker.work_off
          end
        end
        messages = messages.select { |event| names.include?(event.name) }

        assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
        assert_semantic_logger_event(
          messages[0],
          level:     :info,
          name:      "Delayed::Worker",
          message:   "Error while reserving job",
          payload:   {worker: worker.name},
          exception: error
        )
      end

      it "stops the worker once ten reservations in a row have failed, as Delayed Job does" do
        semantic_logger_events do
          Delayed::Job.stub(:reserve, ->(*) { raise IOError, "lost connection" }) do
            9.times { assert_nil worker.send(:reserve_job) }
            assert_raises(Delayed::FatalBackendError) { worker.send(:reserve_job) }
          end
        end

        assert Delayed::Worker.protected_method_defined?(:reserve_job)
      end

      it "logs other text about a job through say" do
        job      = Delayed::Job.enqueue(DelayedSimpleJob.new)
        messages = semantic_logger_events { worker.job_say(job, "RUNNING") }

        assert_equal 1, messages.count
        assert_equal "Job DelayedSimpleJob (id=#{job.id}) RUNNING", messages[0].message
      end
    end

    describe "metrics" do
      it "records how long the job waited, from when it was due" do
        Delayed::Job.enqueue(DelayedSimpleJob.new, queue: "default", run_at: Time.now - 60)
        metrics = semantic_logger_metrics { worker.work_off }

        wait = assert_metric(
          metrics,
          name:       "delayed_job.queue.duration",
          kind:       :histogram,
          unit:       "s",
          scope:      "Delayed::Worker",
          dimensions: {"messaging.system.name" => "delayed_job", "messaging.destination.name" => "default"}
        )

        assert_in_delta 60, wait.value, 5
      end

      it "records a wait of zero for a job due later than now, by a clock that is ahead" do
        job = Delayed::Job.enqueue(DelayedSimpleJob.new)
        job.update_column(:run_at, Time.now + 60)
        Delayed::Job.stub(:reserve, job) do
          metrics = semantic_logger_metrics { worker.send(:reserve_and_run_one_job) }

          assert_metric(metrics, name: "delayed_job.queue.duration", value: 0)
        end
      end

      it "records how long the job ran as messaging.process.duration" do
        Delayed::Job.enqueue(DelayedSimpleJob.new, queue: "default")
        metrics = semantic_logger_metrics { worker.work_off }

        assert_metric(
          metrics,
          name:       "messaging.process.duration",
          kind:       :histogram,
          unit:       "s",
          scope:      "Delayed::Worker",
          dimensions: {
            "messaging.system.name"      => "delayed_job",
            "messaging.destination.name" => "default",
            "messaging.operation.name"   => "process",
            "delayed_job.job.class"      => "DelayedSimpleJob"
          }
        )
      end

      it "records the class of the exception of a job that fails as its error.type" do
        Delayed::Job.enqueue(DelayedBadJob.new)
        metrics = semantic_logger_metrics { worker.work_off }

        assert_metric(
          metrics,
          name:       "messaging.process.duration",
          dimensions: {
            "messaging.system.name"    => "delayed_job",
            "messaging.operation.name" => "process",
            "delayed_job.job.class"    => "DelayedBadJob",
            "error.type"               => "ArgumentError"
          }
        )
      end

      it "records the class of the job that Active Job wraps" do
        adapter = DelayedActiveJob.queue_adapter
        DelayedActiveJob.queue_adapter = :delayed_job
        DelayedActiveJob.perform_later
        metrics = semantic_logger_metrics { worker.work_off }

        assert_metric(
          metrics,
          name:       "messaging.process.duration",
          dimensions: {
            "messaging.system.name"      => "delayed_job",
            "messaging.destination.name" => "default",
            "messaging.operation.name"   => "process",
            "delayed_job.job.class"      => "DelayedActiveJob"
          }
        )
      ensure
        DelayedActiveJob.queue_adapter = adapter
      end

      it "times nothing while no metric appender collects the metrics" do
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        logger = SemanticLogger::Logger.new(Delayed::Worker)
        logger.define_singleton_method(:collecting_metrics?) { false }
        recorded = []
        logger.define_singleton_method(:time) { |name, **| recorded << name }
        Delayed::Worker.stub(:logger, logger) { worker.work_off }

        assert_empty recorded
      end

      it "records no metrics when the Rails metrics are turned off" do
        RailsSemanticLogger::DelayedJob::JobLogger.metrics = false
        Delayed::Job.enqueue(DelayedSimpleJob.new)
        metrics = semantic_logger_metrics { worker.work_off }

        assert_empty(metrics.select { |metric| metric.dimensions&.dig("messaging.system.name") == "delayed_job" })
      ensure
        RailsSemanticLogger::DelayedJob::JobLogger.metrics = true
      end

      it "declares its dimension keys safe from the sensitive keys" do
        RailsSemanticLogger::DelayedJob::JobLogger::DIMENSION_KEYS.each do |key|
          assert_includes RailsSemanticLogger::Metrics.dimension_keys, key
        end
      end
    end
  end
end
