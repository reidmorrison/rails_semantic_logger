require_relative "test_helper"

class StopwatchTest < Minitest::Test
  describe RailsSemanticLogger::Stopwatch do
    let(:stopwatch) do
      Process.stub(:clock_gettime, 10.0) do
        GC.stub(:total_time, 2_000_000) { RailsSemanticLogger::Stopwatch.new }
      end
    end

    it "answers the milliseconds since it started" do
      stopwatch

      Process.stub(:clock_gettime, 11.5) { assert_in_delta 1500.0, stopwatch.duration }
    end

    it "answers the milliseconds that the process spent in garbage collection since it started, to two decimals" do
      stopwatch

      GC.stub(:total_time, 5_456_789) { assert_in_delta 3.46, stopwatch.gc_time }
    end
  end
end
