require_relative "../../test_helper"

module SolidQueueExtensions
  class FlushOnShutdownTest < Minitest::Test
    describe RailsSemanticLogger::SolidQueue::FlushOnShutdown do
      let(:calls) { [] }

      # Records the subscriber and the flush, in the order they run.
      def instrument(channel, &block)
        recorded     = calls
        subscription = ActiveSupport::Notifications.subscribe("#{channel}.solid_queue") { recorded << :subscriber }
        SemanticLogger.stub(:flush, -> { recorded << :flush }) do
          ::SolidQueue.instrument(channel, process: nil, &block)
        end
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end

      it "is prepended to Solid Queue, once it has loaded" do
        assert_includes ::SolidQueue.singleton_class.ancestors, RailsSemanticLogger::SolidQueue::FlushOnShutdown
      end

      it "flushes once a process has shut down, after the subscribers, as Solid Queue then ends it with exit!" do
        result = instrument(:shutdown_process) { :shut_down }

        assert_equal :shut_down, result
        assert_equal %i[subscriber flush], calls
      end

      it "flushes when shutting the process down raises" do
        assert_raises(IOError) { instrument(:shutdown_process) { raise IOError, "closed" } }

        assert_equal %i[subscriber flush], calls
      end

      it "does not flush after any other operation" do
        instrument(:claim) { nil }

        assert_equal %i[subscriber], calls
      end
    end
  end
end
