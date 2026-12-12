module RailsSemanticLogger
  # Times a run of code that no ActiveSupport::Notifications event times, such as a job that Sidekiq
  # or Delayed Job runs: how long it has run, and how long the process spent in garbage collection
  # since it started, as an event's `duration` and `gc_time` are.
  #
  # The time in garbage collection is the whole process's, as Ruby counts it, so in a process that runs
  # several threads it includes the collections that the other threads caused.
  class Stopwatch
    # GC.total_time counts nanoseconds on CRuby, and milliseconds on JRuby.
    GC_TOTAL_TIME_PER_MILLISECOND = RUBY_ENGINE == "jruby" ? 1.0 : 1_000_000.0

    # Returns [Float] the seconds on the monotonic clock.
    def self.clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Returns [Float] the milliseconds that the process has spent in garbage collection, or 0 on a Ruby
    # that does not count them.
    def self.gc_milliseconds
      return 0.0 unless GC.respond_to?(:total_time)

      GC.total_time / GC_TOTAL_TIME_PER_MILLISECOND
    end

    def initialize
      @started_at    = self.class.clock
      @gc_started_at = self.class.gc_milliseconds
    end

    # Returns [Float] the milliseconds since the run started.
    def duration
      (self.class.clock - @started_at) * 1000
    end

    # Returns [Float] the milliseconds that the process spent in garbage collection since the run
    # started, to two decimals, as the log subscribers log an event's gc_time.
    def gc_time
      (self.class.gc_milliseconds - @gc_started_at).round(2)
    end
  end
end
