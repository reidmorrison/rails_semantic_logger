# Writes what Semantic Logger holds when a Solid Queue process has shut down.
#
# Solid Queue ends each process that it forks, its workers, dispatchers and schedulers, with exit!, as
# Puma's plugin ends the supervisor that it forks, which skips the at-exit hooks, and so Semantic
# Logger's flush at exit: the last log entries of each process, and the metrics recorded since the
# last interval, were lost at every deploy or restart. Solid Queue instruments `shutdown_process` as
# the last thing a process does, so the flush follows it, once every subscriber has logged and
# recorded it, whether or not it raised.
#
# A process that Solid Queue does not end with exit!, such as one that `bin/jobs` starts, flushes at
# exit too, which is harmless. Solid Queue runs its `:solid_queue` load hooks as it loads, so this
# loads nothing.
module RailsSemanticLogger
  module SolidQueue
    module FlushOnShutdown
      def instrument(channel, **options, &)
        super
      ensure
        SemanticLogger.flush if channel.to_s == "shutdown_process"
      end
    end
  end
end

ActiveSupport.on_load(:solid_queue, run_once: true) do
  singleton_class.prepend(RailsSemanticLogger::SolidQueue::FlushOnShutdown)
end
