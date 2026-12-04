# Writes what Semantic Logger holds when a Solid Queue process that ends its own process has shut down.
#
# Solid Queue ends each process that it forks, its workers, dispatchers and schedulers, with exit!, as
# Puma's plugin ends the supervisor that it forks, which skips the at-exit hooks, and so Semantic
# Logger's flush at exit: the last log entries of each process, and the metrics recorded since the
# last interval, were lost at every deploy or restart. Solid Queue instruments `shutdown_process` as
# the last thing a process does, so the flush follows it, once every subscriber has logged and
# recorded it, whether or not it raised. It flushes as the flush at exit does, so that an outage of a
# destination does not hold up the shutdown until Solid Queue, or Puma, gives up on the process.
#
# Only a Solid Queue process that ends its own process: a supervisor that runs on its own, such as one
# that `bin/jobs` or Puma's plugin starts, or a process forked from its supervisor. The workers,
# dispatchers and schedulers that a supervisor runs as threads, and the supervisor that Puma's plugin
# runs in the Puma process, shut down in a process that goes on running, which must not flush as if it
# were exiting. A supervisor that ends with exit, such as one that `bin/jobs` starts, flushes at exit
# too, which is harmless.
#
# A flush that fails is reported, never raised: the flush runs in an `ensure`, so its exception would
# replace the one that shutting the process down raised, and in a forked process it would skip the
# exit! that follows, which Solid Queue calls rather than let Ruby run the finalizers of the objects
# still alive, such as SQLite database handles whose lock a killed thread can leave held, deadlocking
# the exit.
#
# Solid Queue ends a process that it terminates at once, such as after its shutdown timeout, or on
# QUIT, with exit! and no `shutdown_process`, which still loses them.
#
# Solid Queue runs its `:solid_queue` load hooks as it loads, so this loads nothing.
module RailsSemanticLogger
  module SolidQueue
    module FlushOnShutdown
      def instrument(channel, **options, &)
        super
      ensure
        FlushOnShutdown.flush if channel.to_s == "shutdown_process" && FlushOnShutdown.ends_process?(options[:process])
      end

      # Flushes as the process exits, and reports a failure rather than raising it.
      def self.flush
        SemanticLogger.flush(exiting: true)
      rescue StandardError => e
        report(e)
      end

      def self.report(exception)
        SemanticLogger.internal_logger.warn(
          "#{name} failed to flush as the Solid Queue process shut down.", exception
        )
      rescue StandardError
        nil
      end
      private_class_method :report

      # Whether the Solid Queue process that has shut down ends the process that it runs in. A supervisor
      # knows whether it runs on its own; a process that it supervises runs in a process of its own when
      # it runs in another one than its supervisor, which registers, and so records its pid, before it
      # forks them.
      def self.ends_process?(process)
        return process.standalone? if process.is_a?(::SolidQueue::Supervisor)

        supervisor = process.supervisor if process.respond_to?(:supervisor)
        supervisor.present? && supervisor.pid != ::Process.pid
      end
    end
  end
end

ActiveSupport.on_load(:solid_queue, run_once: true) do
  singleton_class.prepend(RailsSemanticLogger::SolidQueue::FlushOnShutdown)
end
