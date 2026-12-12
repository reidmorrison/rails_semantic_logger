require_relative "../../test_helper"

module SolidQueueExtensions
  class FlushOnShutdownTest < Minitest::Test
    # A process that a supervisor runs: forked when its supervisor runs in another process.
    Supervised = Struct.new(:supervisor)
    Owner      = Struct.new(:pid)

    describe RailsSemanticLogger::SolidQueue::FlushOnShutdown do
      let(:calls) { [] }

      let(:forked) { Supervised.new(Owner.new(::Process.pid + 1)) }

      # A supervisor that runs on its own, or not, such as the one Puma's plugin runs in its process.
      def supervisor(standalone:)
        ::SolidQueue::Supervisor.allocate.tap do |supervisor|
          supervisor.define_singleton_method(:standalone?) { standalone }
        end
      end

      # Records the subscriber and the flush, in the order they run.
      def instrument(channel, process: forked, &block)
        recorded     = calls
        subscription = ActiveSupport::Notifications.subscribe("#{channel}.solid_queue") { recorded << :subscriber }
        SemanticLogger.stub(:flush, ->(exiting: false) { recorded << [:flush, exiting] }) do
          ::SolidQueue.instrument(channel, process: process, &block)
        end
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end

      it "is prepended to Solid Queue, once it has loaded" do
        assert_includes ::SolidQueue.singleton_class.ancestors, RailsSemanticLogger::SolidQueue::FlushOnShutdown
      end

      it "flushes as the process exits once a forked process has shut down, after the subscribers" do
        result = instrument(:shutdown_process) { :shut_down }

        assert_equal :shut_down, result
        assert_equal [:subscriber, [:flush, true]], calls
      end

      it "flushes when shutting the process down raises" do
        assert_raises(IOError) { instrument(:shutdown_process) { raise IOError, "closed" } }

        assert_equal [:subscriber, [:flush, true]], calls
      end

      # In an ensure, its exception would replace the one that shutting down raised, and in a forked
      # process skip the exit! that follows.
      it "reports a flush that raises, rather than raising it" do
        internal = SemanticLogger::Test::CaptureLogEvents.new
        result   = SemanticLogger.stub(:internal_logger, internal) do
          SemanticLogger.stub(:flush, ->(**) { raise IOError, "closed" }) do
            ::SolidQueue.instrument(:shutdown_process, process: forked) { :shut_down }
          end
        end

        assert_equal :shut_down, result
        assert_equal 1, internal.events.size
        assert_includes internal.events[0].message, "failed to flush"
        assert_kind_of IOError, internal.events[0].exception
      end

      it "keeps the exception of shutting down when the flush raises too" do
        SemanticLogger.stub(:internal_logger, SemanticLogger::Test::CaptureLogEvents.new) do
          SemanticLogger.stub(:flush, ->(**) { raise IOError, "flush" }) do
            error = assert_raises(ArgumentError) do
              ::SolidQueue.instrument(:shutdown_process, process: forked) { raise ArgumentError, "shutdown" }
            end

            assert_equal "shutdown", error.message
          end
        end
      end

      it "reports a check of the process that raises, and keeps the exception of shutting down" do
        owner    = Object.new.tap { |o| o.define_singleton_method(:pid) { raise IOError, "pid" } }
        broken   = Supervised.new(owner)
        internal = SemanticLogger::Test::CaptureLogEvents.new
        error    = SemanticLogger.stub(:internal_logger, internal) do
          assert_raises(ArgumentError) do
            instrument(:shutdown_process, process: broken) { raise ArgumentError, "shutdown" }
          end
        end

        assert_equal "shutdown", error.message
        assert_equal %i[subscriber], calls
        assert_kind_of IOError, internal.events[0].exception
      end

      it "flushes once a supervisor that runs on its own has shut down" do
        instrument(:shutdown_process, process: supervisor(standalone: true)) { nil }

        assert_equal [:subscriber, [:flush, true]], calls
      end

      it "does not flush once a supervisor that runs in another's process has shut down, as that goes on" do
        instrument(:shutdown_process, process: supervisor(standalone: false)) { nil }

        assert_equal %i[subscriber], calls
      end

      # The supervisor of Solid Queue 1.0 to 1.2 always runs on its own, and ends with exit, which flushes.
      it "neither flushes nor reports anything once a supervisor without standalone? has shut down" do
        older    = Class.new(::SolidQueue::Supervisor) { undef_method :standalone? }.allocate
        internal = SemanticLogger::Test::CaptureLogEvents.new
        SemanticLogger.stub(:internal_logger, internal) do
          instrument(:shutdown_process, process: older) { nil }
        end

        assert_equal %i[subscriber], calls
        assert_empty internal.events
      end

      it "does not flush once a process that runs as a thread of its supervisor's process has shut down" do
        instrument(:shutdown_process, process: Supervised.new(Owner.new(::Process.pid))) { nil }

        assert_equal %i[subscriber], calls
      end

      it "does not flush once a process that no supervisor runs has shut down" do
        instrument(:shutdown_process, process: Supervised.new(nil)) { nil }

        assert_equal %i[subscriber], calls
      end

      it "does not flush after any other operation" do
        instrument(:claim) { nil }

        assert_equal %i[subscriber], calls
      end
    end
  end
end
