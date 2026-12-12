module RailsSemanticLogger
  # Times a run of code that no ActiveSupport::Notifications event times, such as a job that Sidekiq
  # or Delayed Job runs: how long it has run, and how long the process spent in garbage collection
  # since it started, as an event's `duration` and `gc_time` are.
  #
  # The time in garbage collection is the whole process's, as Ruby counts it, so in a process that runs
  # several threads it includes the collections that the other threads caused.
  class Stopwatch
    def initialize
      @started_at    = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @gc_started_at = GC.total_time
    end

    # Returns [Float] the milliseconds since the run started.
    def duration
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at) * 1000
    end

    # Returns [Float] the milliseconds that the process spent in garbage collection since the run
    # started, to two decimals, as the log subscribers log an event's gc_time.
    def gc_time
      ((GC.total_time - @gc_started_at) / 1_000_000.0).round(2)
    end
  end
end
