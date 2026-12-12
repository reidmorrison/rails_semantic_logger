require_relative "test_helper"

class StopwatchTest < Minitest::Test
  describe RailsSemanticLogger::Stopwatch do
    let(:stopwatch_class) { RailsSemanticLogger::Stopwatch }
    let(:stopwatch) do
      stopwatch_class.stub(:clock, 10.0) do
        stopwatch_class.stub(:gc_milliseconds, 2.0) { stopwatch_class.new }
      end
    end

    it "answers the milliseconds since it started" do
      stopwatch

      stopwatch_class.stub(:clock, 11.5) { assert_in_delta 1500.0, stopwatch.duration }
    end

    it "answers the milliseconds that the process spent in garbage collection since it started, to two decimals" do
      stopwatch

      stopwatch_class.stub(:gc_milliseconds, 5.456789) { assert_in_delta 3.46, stopwatch.gc_time }
    end

    it "reads the garbage collection time of the process in milliseconds" do
      GC.stub(:total_time, 3_000_000) do
        expected = RUBY_ENGINE == "jruby" ? 3_000_000.0 : 3.0

        assert_in_delta expected, stopwatch_class.gc_milliseconds
      end
    end

    it "reads no garbage collection time on a Ruby that does not count it" do
      GC.stub(:respond_to?, ->(name, *) { name != :total_time }) do
        assert_in_delta 0.0, stopwatch_class.gc_milliseconds
      end
    end
  end
end
