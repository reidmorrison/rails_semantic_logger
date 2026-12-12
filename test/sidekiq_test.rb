require_relative "test_helper"

class SidekiqTest < Minitest::Test
  # Cannot use inline testing since it bypasses the Sidekiq logging calls.
  describe Sidekiq::Worker do
    let(:job) { SimpleJob }
    let(:args) { [] }

    describe "#logger" do
      it "has its own logger with the same name as the job" do
        assert_kind_of SemanticLogger::Logger, SimpleJob.logger
        assert_kind_of SemanticLogger::Logger, job.logger
        assert_equal job.logger.name, job.name
        refute_same Sidekiq.logger, job.logger
      end
    end

    describe "#perform" do
      let(:config) { Sidekiq.default_configuration }
      let(:msg) { Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => (Time.now - 60).to_f}) }
      let(:uow) { Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg) }
      # Sidekiq requires a callback block; the tests never exercise it.
      let(:processor) do
        Sidekiq::Processor.new(config.default_capsule) { |*_args| nil }
      end

      it "a simple job" do
        # SimpleJob.perform_async
        messages = semantic_logger_events do
          processor.send(:process, uow)
        end

        assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }

        assert_semantic_logger_event(
          messages[0],
          level:      :info,
          name:       "SimpleJob",
          message:    "Start #perform",
          metric:     :nil,
          named_tags: {jid: nil, class: "SimpleJob", queue: "default"}
        )

        assert_semantic_logger_event(
          messages[1],
          level:      :info,
          name:       "SimpleJob",
          message:    "Completed #perform",
          metric:     :nil,
          named_tags: {jid: nil, class: "SimpleJob", queue: "default"}
        )
        assert_kind_of Float, messages[1].duration
        assert_kind_of Float, messages[1].payload[:gc_time]
      end

      it "a simple job with Sidekiq 8+ timestamp (milliseconds)" do
        # Sidekiq 8+ stores enqueued_at as milliseconds since epoch (Integer)
        enqueued_at_ms = (Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) - 60_000).to_i
        msg_sidekiq8 = Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => enqueued_at_ms})
        uow_sidekiq8 = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg_sidekiq8)

        messages = semantic_logger_events do
          processor.send(:process, uow_sidekiq8)
        end

        assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }

        assert_semantic_logger_event(
          messages[0],
          level:      :info,
          name:       "SimpleJob",
          message:    "Start #perform",
          metric:     :nil,
          named_tags: {jid: nil, class: "SimpleJob", queue: "default"}
        )

        assert_semantic_logger_event(
          messages[1],
          level:      :info,
          name:       "SimpleJob",
          message:    "Completed #perform",
          metric:     :nil,
          named_tags: {jid: nil, class: "SimpleJob", queue: "default"}
        )
        assert_kind_of Float, messages[1].duration
      end

      it "records the queue latency in seconds, as a histogram" do
        metrics = semantic_logger_metrics { processor.send(:process, uow) }

        latency = assert_metric(
          metrics,
          name:       "sidekiq.queue.duration",
          kind:       :histogram,
          unit:       "s",
          dimensions: {"messaging.system.name" => "sidekiq", "messaging.destination.name" => "default"}
        )

        assert_in_delta 60, latency.value, 5
      end

      it "records the queue latency in seconds when Sidekiq 8+ enqueued it in milliseconds" do
        enqueued_at_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) - 60_000
        msg            = Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => enqueued_at_ms})
        unit_of_work   = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg)

        metrics = semantic_logger_metrics { processor.send(:process, unit_of_work) }

        latency = assert_metric(metrics, name: "sidekiq.queue.duration", kind: :histogram, unit: "s")

        assert_in_delta 60, latency.value, 5
      end

      it "records a latency of zero when the job was enqueued by a host whose clock is ahead" do
        ahead = [
          Time.now.to_f + 60,
          Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) + 60_000
        ]
        ahead.each do |enqueued_at|
          msg = Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => enqueued_at})
          unit_of_work = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg)

          metrics = semantic_logger_metrics { processor.send(:process, unit_of_work) }

          assert_metric(metrics, name: "sidekiq.queue.duration", kind: :histogram, value: 0)
        end
      end

      it "reads enqueued_at in seconds or milliseconds by its size, whatever its type" do
        enqueued = Time.now.to_f - 60
        {
          "an Integer in seconds"      => enqueued.to_i,
          "a Float in seconds"         => enqueued,
          "an Integer in milliseconds" => (enqueued * 1000).to_i,
          "a Float in milliseconds"    => enqueued * 1000
        }.each do |label, enqueued_at|
          msg          = Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => enqueued_at})
          unit_of_work = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg)

          metrics = semantic_logger_metrics { processor.send(:process, unit_of_work) }

          latency = assert_metric(metrics, name: "sidekiq.queue.duration", kind: :histogram, unit: "s")

          assert_in_delta 60, latency.value, 5, label
        end
      end

      it "records no queue latency for a job with no enqueued_at" do
        msg          = Sidekiq.dump_json({"class" => job.to_s, "args" => args})
        unit_of_work = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg)

        metrics = semantic_logger_metrics { processor.send(:process, unit_of_work) }

        assert_empty(metrics.select { |metric| metric.name == "sidekiq.queue.duration" })
      end

      it "records no queue latency, and runs the job, when its enqueued_at is not a number" do
        msg          = Sidekiq.dump_json({"class" => job.to_s, "args" => args, "enqueued_at" => "2026-12-12T00:00:00Z"})
        unit_of_work = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg)

        metrics = semantic_logger_metrics { processor.send(:process, unit_of_work) }

        assert_empty(metrics.select { |metric| metric.name == "sidekiq.queue.duration" })
        process = assert_metric(metrics, name: "messaging.process.duration")

        refute process.dimensions.key?("error.type"), process.dimensions
      end

      it "records the job metrics through Sidekiq's logger, the meter of every job's metrics" do
        sidekiq  = SemanticLogger::Logger.new(::Sidekiq)
        recorded = []
        sidekiq.define_singleton_method(:time) do |name, **options, &block|
          recorded << name
          super(name, **options, &block)
        end
        metrics = ::Sidekiq.stub(:logger, sidekiq) { semantic_logger_metrics { processor.send(:process, uow) } }

        assert_equal "Sidekiq", sidekiq.name
        assert_equal %w[sidekiq.queue.duration messaging.process.duration], recorded
        assert_metric(metrics, name: "messaging.process.duration", kind: :histogram)
      end

      it "records how long the job ran as messaging.process.duration" do
        metrics = semantic_logger_metrics { processor.send(:process, uow) }

        assert_metric(
          metrics,
          name:       "messaging.process.duration",
          kind:       :histogram,
          unit:       "s",
          dimensions: {
            "messaging.system.name"      => "sidekiq",
            "messaging.destination.name" => "default",
            "messaging.operation.name"   => "process",
            "sidekiq.job.class"          => "SimpleJob"
          }
        )
      end

      it "records the metrics when perform messages are disabled" do
        RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = false

        metrics = semantic_logger_metrics { processor.send(:process, uow) }

        assert_metric(metrics, name: "sidekiq.queue.duration", kind: :histogram)
        assert_metric(metrics, name: "messaging.process.duration", kind: :histogram)
      ensure
        RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = true
      end

      it "times nothing while no metric appender collects the metrics" do
        sidekiq  = SemanticLogger::Logger.new(::Sidekiq)
        recorded = []
        sidekiq.define_singleton_method(:collecting_metrics?) { false }
        sidekiq.define_singleton_method(:time) do |name, **, &block|
          recorded << name
          block&.call
        end
        ::Sidekiq.stub(:logger, sidekiq) { processor.send(:process, uow) }

        assert_empty recorded
      end

      it "records no metrics when the Rails metrics are turned off" do
        RailsSemanticLogger::Sidekiq::JobLogger.metrics = false

        metrics = semantic_logger_metrics { processor.send(:process, uow) }

        assert_empty metrics
      ensure
        RailsSemanticLogger::Sidekiq::JobLogger.metrics = true
      end

      it "logs a job with no class through Sidekiq's logger" do
        job_logger = RailsSemanticLogger::Sidekiq::JobLogger.new(config)

        messages = semantic_logger_events do
          job_logger.call({"jid" => "1"}, "default") { nil }
        end

        assert_equal %w[Sidekiq Sidekiq], messages.map(&:name), -> { messages.collect(&:to_h).ai }
      end

      it "does not emit perform messages when disabled" do
        RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = false

        messages = semantic_logger_events do
          processor.send(:process, uow)
        end

        assert_equal 0, messages.count, -> { messages.collect(&:to_h).ai }
      ensure
        RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = true
      end

      # Sidekiq 7.3 and later pass their config to the job logger, with skip_default_job_logging.
      if Gem::Version.new(Sidekiq::VERSION) >= Gem::Version.new("7.3")
        it "does not emit perform messages when skip_default_job_logging is set" do
          config[:skip_default_job_logging] = true

          messages = semantic_logger_events do
            processor.send(:process, uow)
          end

          assert_equal 0, messages.count, -> { messages.collect(&:to_h).ai }
        ensure
          config[:skip_default_job_logging] = false
        end
      end

      # Sidekiq 8 added logged_job_attributes.
      if Sidekiq::VERSION.to_i >= 8
        it "adds logged_job_attributes from the Sidekiq config to the logging context" do
          config[:logged_job_attributes] = %w[bid tags priority]
          msg_with_priority = Sidekiq.dump_json(
            {"class" => job.to_s, "args" => args, "enqueued_at" => (Time.now - 60).to_f, "priority" => "high"}
          )
          uow_with_priority = Sidekiq::BasicFetch::UnitOfWork.new("queue:default", msg_with_priority)

          messages = semantic_logger_events do
            processor.send(:process, uow_with_priority)
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }

          assert_semantic_logger_event(
            messages[0],
            level:      :info,
            name:       "SimpleJob",
            message:    "Start #perform",
            named_tags: {jid: nil, class: "SimpleJob", priority: "high", queue: "default"}
          )
        ensure
          config[:logged_job_attributes] = %w[bid tags]
        end
      end

      describe "with Bad Job" do
        let(:job) { BadJob }

        it "a job that raises an exception" do
          # BadJob.perform_async
          messages = semantic_logger_events do
            assert_raises ArgumentError do
              processor.send(:process, uow)
            end
          end

          assert_equal 3, messages.count, -> { messages.collect(&:to_h).ai }

          assert_semantic_logger_event(
            messages[0],
            level:      :info,
            name:       "BadJob",
            message:    "Start #perform",
            metric:     :nil,
            named_tags: {jid: nil, class: "BadJob", queue: "default"},
            exception:  :nil
          )

          assert_semantic_logger_event(
            messages[1],
            level:      :error,
            name:       "BadJob",
            message:    "Completed #perform",
            metric:     :nil,
            named_tags: {jid: nil, class: "BadJob", queue: "default"},
            exception:  ArgumentError
          )
          assert_kind_of Float, messages[1].duration

          assert_semantic_logger_event(
            messages[2],
            level:      :info,
            name:       "BadJob",
            message:    "Job raised exception",
            named_tags: {jid: nil, class: "BadJob"},
            exception:  :nil
          )
          # The message is Sidekiq's context: the payload does not repeat it.
          refute messages[2].payload.key?(:context), messages[2].payload
          assert_equal "BadJob", messages[2].payload[:job]["class"]
          refute messages[2].payload[:job].key?("args"), messages[2].payload
        end

        it "records the class that a retried job raised, not Sidekiq's Handled" do
          job_logger = RailsSemanticLogger::Sidekiq::JobLogger.new(config)
          item       = {"class" => "BadJob", "jid" => "1", "enqueued_at" => Time.now.to_f}

          metrics = semantic_logger_metrics do
            assert_raises(Sidekiq::JobRetry::Handled) do
              job_logger.call(item, "default") do
                raise ArgumentError, "boom"
              rescue ArgumentError
                raise Sidekiq::JobRetry::Handled
              end
            end
          end

          assert_equal "ArgumentError",
                       assert_metric(metrics, name: "messaging.process.duration").dimensions["error.type"]
        end

        it "records no error.type for an iterable job that Sidekiq interrupted and re-queued" do
          skip "Sidekiq 7.3 added iterable jobs" unless defined?(Sidekiq::Job::InterruptHandler)

          job_logger     = RailsSemanticLogger::Sidekiq::JobLogger.new(config)
          item           = {"class" => "BadJob", "jid" => "1", "enqueued_at" => Time.now.to_f}
          handler        = Sidekiq::Job::InterruptHandler.new
          handler.config = config
          requeued       = []
          client         = Object.new
          client.define_singleton_method(:push) { |job| requeued << job }
          raised = nil

          metrics = semantic_logger_metrics do
            Sidekiq::Client.stub(:new, client) do
              raised = assert_raises(Sidekiq::JobRetry::Skip) do
                job_logger.call(item, "default") do
                  handler.call(nil, item, "default") { raise Sidekiq::Job::Interrupted }
                end
              end
            end
          end

          # Sidekiq still gets the exception that it acknowledges the job for, with its cause.
          assert_kind_of Sidekiq::Job::Interrupted, raised.cause
          assert_equal [item], requeued

          duration = assert_metric(metrics, name: "messaging.process.duration", kind: :histogram)

          refute duration.dimensions.key?("error.type")
          assert_equal "BadJob", duration.dimensions["sidekiq.job.class"]
        end

        it "records no error.type for a job skipped for any other reason, as Sidekiq does not count it as failed" do
          job_logger = RailsSemanticLogger::Sidekiq::JobLogger.new(config)
          item       = {"class" => "BadJob", "jid" => "1", "enqueued_at" => Time.now.to_f}

          metrics = semantic_logger_metrics do
            RailsSemanticLogger::Sidekiq::JobLogger.stub(:skip_is_not_failure?, true) do
              assert_raises(Sidekiq::JobRetry::Skip) do
                job_logger.call(item, "default") do
                  raise ArgumentError, "boom"
                rescue ArgumentError
                  raise Sidekiq::JobRetry::Skip
                end
              end
            end
          end

          refute assert_metric(metrics, name: "messaging.process.duration").dimensions.key?("error.type")
        end

        it "records the error.type of a job that Sidekiq before 7.3 will retry, which it raises Skip in place of" do
          job_logger = RailsSemanticLogger::Sidekiq::JobLogger.new(config)
          item       = {"class" => "BadJob", "jid" => "1", "enqueued_at" => Time.now.to_f}

          metrics = semantic_logger_metrics do
            RailsSemanticLogger::Sidekiq::JobLogger.stub(:skip_is_not_failure?, false) do
              assert_raises(Sidekiq::JobRetry::Skip) do
                job_logger.call(item, "default") do
                  raise ArgumentError, "boom"
                rescue ArgumentError
                  raise Sidekiq::JobRetry::Skip
                end
              end
            end
          end

          assert_equal "ArgumentError",
                       assert_metric(metrics, name: "messaging.process.duration").dimensions["error.type"]
        end

        it "records the error.type of a job that Sidekiq stopped as it shut down, as Sidekiq counts it as failed" do
          job_logger = RailsSemanticLogger::Sidekiq::JobLogger.new(config)
          item       = {"class" => "BadJob", "jid" => "1", "enqueued_at" => Time.now.to_f}

          metrics = semantic_logger_metrics do
            assert_raises(Sidekiq::Shutdown) do
              job_logger.call(item, "default") { raise Sidekiq::Shutdown }
            end
          end

          assert_equal "Sidekiq::Shutdown",
                       assert_metric(metrics, name: "messaging.process.duration").dimensions["error.type"]
        end

        it "records the exception class as the error.type of the job's duration" do
          metrics = semantic_logger_metrics do
            assert_raises(ArgumentError) { processor.send(:process, uow) }
          end

          duration = assert_metric(metrics, name: "messaging.process.duration", kind: :histogram)

          assert_equal "ArgumentError", duration.dimensions["error.type"]
        end
      end
    end

    # Unit tests for the job logger's Sidekiq 8 configuration options.
    # These run on all Sidekiq versions since the config is passed in directly.
    describe RailsSemanticLogger::Sidekiq::JobLogger do
      let(:item) { {"jid" => "123", "class" => "SimpleJob", "queue" => "default", "priority" => "high"} }

      describe "skip_default_job_logging" do
        let(:job_logger) { RailsSemanticLogger::Sidekiq::JobLogger.new({skip_default_job_logging: true}) }

        it "suppresses perform messages but still runs the job" do
          performed = false
          messages  = semantic_logger_events do
            job_logger.call(item, "default") { performed = true }
          end

          assert performed
          assert_equal 0, messages.count, -> { messages.collect(&:to_h).ai }
        end
      end

      describe "a job that fails" do
        let(:job_logger) { RailsSemanticLogger::Sidekiq::JobLogger.new(Sidekiq.default_configuration) }

        it "logs the exception that the job raised, not Sidekiq's Handled, when Sidekiq will retry it" do
          messages = semantic_logger_events do
            assert_raises(Sidekiq::JobRetry::Handled) do
              job_logger.call(item, "default") do
                raise ArgumentError, "boom"
              rescue ArgumentError
                raise Sidekiq::JobRetry::Handled
              end
            end
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[1], level: :error, message: "Completed #perform",
exception: ArgumentError)
          assert_equal "boom", messages[1].exception.message
          assert_kind_of Float, messages[1].duration
          assert_kind_of Float, messages[1].payload[:gc_time]
        end

        it "logs an iterable job that Sidekiq interrupted and re-queued as interrupted, not as an error" do
          skip "Sidekiq 7.3 added iterable jobs" unless defined?(Sidekiq::Job::InterruptHandler)

          messages = semantic_logger_events do
            assert_raises(Sidekiq::JobRetry::Skip) do
              job_logger.call(item, "default") do
                raise Sidekiq::Job::Interrupted
              rescue Sidekiq::Job::Interrupted
                raise Sidekiq::JobRetry::Skip
              end
            end
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[1], level: :info, message: "Interrupted #perform", exception: :nil)
          assert_kind_of Float, messages[1].duration
          assert_kind_of Float, messages[1].payload[:gc_time]
        end

        it "does not log a job that completed as failed when logging its completion raises" do
          logger   = SemanticLogger["SimpleJob"]
          info     = ->(*_args, **kwargs) { raise IOError, "disk full" if kwargs[:message] == "Completed #perform" }
          messages = semantic_logger_events do
            assert_raises(IOError) do
              logger.stub(:info, info) do
                SemanticLogger.stub(:[], logger) { job_logger.call(item, "default") { nil } }
              end
            end
          end

          assert_empty messages.select { |message| message.level == :error }, -> { messages.collect(&:to_h).ai }
        end

        it "logs a job skipped for any other reason as skipped, not as an error" do
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::JobLogger.stub(:skip_is_not_failure?, true) do
              assert_raises(Sidekiq::JobRetry::Skip) do
                job_logger.call(item, "default") do
                  raise ArgumentError, "boom"
                rescue ArgumentError
                  raise Sidekiq::JobRetry::Skip
                end
              end
            end
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[1], level: :info, message: "Skipped #perform", exception: :nil)
          assert_kind_of Float, messages[1].duration
          assert_kind_of Float, messages[1].payload[:gc_time]
        end

        it "logs the error of a job that Sidekiq before 7.3 will retry, which it raises Skip in place of" do
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::JobLogger.stub(:skip_is_not_failure?, false) do
              assert_raises(Sidekiq::JobRetry::Skip) do
                job_logger.call(item, "default") do
                  raise ArgumentError, "boom"
                rescue ArgumentError
                  raise Sidekiq::JobRetry::Skip
                end
              end
            end
          end

          assert_semantic_logger_event(messages[1], level: :error, message: "Completed #perform",
exception: ArgumentError)
        end

        it "logs a job that Sidekiq stopped as it shut down as interrupted, not as an error" do
          messages = semantic_logger_events do
            assert_raises(Sidekiq::Shutdown) do
              job_logger.call(item, "default") { raise Sidekiq::Shutdown }
            end
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[1], level: :info, message: "Interrupted #perform", exception: :nil)
          assert_kind_of Float, messages[1].duration
        end
      end

      describe "the default error handler" do
        let(:job_hash) { {"jid" => "123", "class" => "SimpleJob", "queue" => "default", "args" => [1]} }

        it "logs Sidekiq's context as the message, with the job's named tags" do
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              ArgumentError.new("boom"), {context: "Job raised exception", job: job_hash}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            level:      :info,
            name:       "SimpleJob",
            message:    "Job raised exception",
            named_tags: {jid: "123", class: "SimpleJob", queue: "default"},
            payload:    {job: job_hash.except("args")},
            exception:  :nil
          )
        end

        # No job logger logged it: an exception outside any job, such as in a lifecycle event.
        it "logs the exception of a context without a job at error, through Sidekiq's logger" do
          exception = ArgumentError.new("boom")
          messages  = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              exception, {context: "Exception during Sidekiq lifecycle event", event: :startup}
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            level:      :error,
            name:       "Sidekiq",
            message:    "Exception during Sidekiq lifecycle event",
            payload:    {event: :startup},
            named_tags: {},
            exception:  exception
          )
        end

        it "never logs the arguments of a job, which Active Job's log_arguments = false keeps out of its own entries" do
          wrapped = job_hash.merge(
            "class"   => "Sidekiq::ActiveJob::Wrapper",
            "wrapped" => "SecretJob",
            "args"    => [{"job_class" => "SecretJob", "arguments" => ["s3cr3t"]}]
          )
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              ArgumentError.new("boom"), {context: "Job raised exception", job: wrapped}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          refute messages[0].payload[:job].key?("args"), messages[0].payload
          assert_equal "SecretJob", messages[0].payload[:job]["wrapped"]
        end

        it "never logs the backtrace of a previous failure, a large compressed blob" do
          retried  = job_hash.merge("error_backtrace" => "eJzLSM3JyVcozy/KSQEAGgQEXQ==", "retry_count" => 1)
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              ArgumentError.new("boom"), {context: "Job raised exception", job: retried}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          refute messages[0].payload[:job].key?("error_backtrace"), messages[0].payload
          assert_equal 1, messages[0].payload[:job]["retry_count"]
        end

        # As the job logger names its entries, so that every entry about a job has the same logger name.
        it "names its logger after the job's class, or the class that Active Job wraps, not its display_class" do
          wrapped  = job_hash.merge("wrapped" => "WrappedJob", "display_class" => "Display")
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              ArgumentError.new("boom"), {context: "Job raised exception", job: wrapped}, Sidekiq.default_configuration
            )
          end

          assert_equal ["WrappedJob"], messages.map(&:name)
        end

        it "never logs the raw job that Sidekiq could not parse, which holds its arguments" do
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              JSON::ParserError.new("unexpected token"),
              {context: "Invalid JSON for job", jobstr: '{"class":"SecretJob","args":["s3cr3t"'}
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[0], level: :error, message: "Invalid JSON for job",
                                                    exception: JSON::ParserError)
          assert_nil messages[0].payload
        end

        # Sidekiq's scheduled job poller and processor report their exceptions with no context.
        it "logs the exception of an empty context at error, with a fixed message" do
          exception = IOError.new("connection lost")
          messages  = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(exception, {}, Sidekiq.default_configuration)
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[0], level: :error, name: "Sidekiq", message: "Sidekiq raised exception",
                                                    exception: exception)
          assert_nil messages[0].payload
        end

        # As Sidekiq reports the exception of a load hook, by the hook's name.
        it "logs the rest of a context without a message in the payload, with a fixed message" do
          exception = ArgumentError.new("boom")
          messages  = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              exception, {hook: :api}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            level:     :error,
            name:      "Sidekiq",
            message:   "Sidekiq raised exception",
            payload:   {hook: :api},
            exception: exception
          )
        end

        # Sidekiq 7.0 to 7.1.4 call each handler with two arguments, after adding their config to the context.
        describe "called with Sidekiq's config in the context" do
          let(:config) do
            Sidekiq::Config.new.tap { |config| config[:job_logger] = Sidekiq::JobLogger }
          end

          it "reads the job logger from that config, and never logs the config" do
            exception = ArgumentError.new("boom")
            messages  = semantic_logger_events do
              RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
                exception, {context: "Job raised exception", job: job_hash, _config: config}
              )
            end

            assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
            # Sidekiq's own job logger, which the config names, does not log the job's exception.
            assert_semantic_logger_event(
              messages[0],
              level:      :error,
              message:    "Job raised exception",
              named_tags: {jid: "123", class: "SimpleJob", queue: "default"},
              payload:    {job: job_hash.except("args")},
              exception:  exception
            )
          end

          it "logs no payload for a context that holds only the config" do
            exception = IOError.new("connection lost")
            messages  = semantic_logger_events do
              RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(exception, {_config: config})
            end

            assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
            assert_semantic_logger_event(messages[0], level: :error, message: "Sidekiq raised exception",
                                                      exception: exception)
            assert_nil messages[0].payload
          end
        end

        # The job logger never saw it: Sidekiq reports it after the job ran.
        it "logs the exception of a job's retries_exhausted block at error, with the job's named tags" do
          exception = ArgumentError.new("boom")
          messages  = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              exception, {context: "Error calling retries_exhausted", job: job_hash}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            level:      :error,
            message:    "Error calling retries_exhausted",
            named_tags: {jid: "123", class: "SimpleJob", queue: "default"},
            exception:  exception
          )
        end

        it "logs the exception of a job at error while Sidekiq runs another job logger" do
          exception = ArgumentError.new("boom")
          config    = Sidekiq::Config.new
          config[:job_logger] = Sidekiq::JobLogger
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              exception, {context: "Job raised exception", job: job_hash}, config
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(messages[0], level: :error, message: "Job raised exception",
exception: exception)
        end

        it "logs the exception of a job at error while the job logger's perform messages are off" do
          exception = ArgumentError.new("boom")
          RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = false
          messages = semantic_logger_events do
            RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER.call(
              exception, {context: "Job raised exception", job: job_hash}, Sidekiq.default_configuration
            )
          end

          assert_equal 1, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            level:      :error,
            message:    "Job raised exception",
            named_tags: {jid: "123", class: "SimpleJob", queue: "default"},
            exception:  exception
          )
        ensure
          RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = true
        end
      end

      describe "logged_job_attributes" do
        let(:job_logger) { RailsSemanticLogger::Sidekiq::JobLogger.new({logged_job_attributes: %w[bid tags priority]}) }

        it "adds configured job attributes to the logging context" do
          messages = semantic_logger_events do
            job_logger.prepare(item) do
              # The block stands in for the job body; only the surrounding logging is asserted.
              job_logger.call(item, "default") { nil }
            end
          end

          assert_equal 2, messages.count, -> { messages.collect(&:to_h).ai }
          assert_semantic_logger_event(
            messages[0],
            message:    "Start #perform",
            named_tags: {jid: "123", class: "SimpleJob", priority: "high", queue: "default"}
          )
        end
      end

      describe "#tags" do
        let(:job_logger) { RailsSemanticLogger::Sidekiq::JobLogger.new }

        it "tags a job that Active Job wraps with its Active Job job_id, as Active Job's entries are" do
          job_hash = {
            "jid"     => "abc", "class" => "Sidekiq::ActiveJob::Wrapper", "wrapped" => "SimpleJob",
            "queue"   => "default",
            "args"    => [{"job_class" => "SimpleJob", "job_id" => "0d1e2f", "arguments" => []}]
          }

          assert_equal({jid: "abc", class: "SimpleJob", job_id: "0d1e2f", queue: "default"}, job_logger.tags(job_hash))
        end

        it "tags no job_id for a job that Active Job does not wrap" do
          job_hash = {"jid" => "abc", "class" => "SimpleJob", "args" => [{"job_id" => "not an Active Job"}]}

          refute job_logger.tags(job_hash).key?(:job_id)
        end
      end
    end
  end
end
