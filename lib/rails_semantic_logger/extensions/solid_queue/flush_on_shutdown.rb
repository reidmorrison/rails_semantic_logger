# Writes what Semantic Logger holds when a Solid Queue process that ends its own process has shut down.
#
# From Solid Queue 1.7.2, Solid Queue ends each process that it forks, its workers, dispatchers and
# schedulers, with exit!, as Puma's plugin ends the supervisor that it forks, which skips the at-exit
# hooks, and so Semantic Logger's flush at exit: the last log entries of each process, and the metrics
# recorded since the last interval, were lost at every deploy or restart. Solid Queue instruments
# `shutdown_process` as the last thing a process does, so the flush follows it, once every subscriber
# has logged and recorded it, whether or not it raised. It flushes as the flush at exit does, so that
# an outage of a destination does not hold up the shutdown until Solid Queue, or Puma, gives up on the
# process.
#
# Only a Solid Queue process that ends its own process: a supervisor that runs on its own, such as one
# that `bin/jobs` starts, or that Puma's plugin forks (`solid_queue_mode :fork`, its default), or a
# process forked from its supervisor. The workers, dispatchers and schedulers that a supervisor runs as
# threads, and the supervisor that Puma's plugin runs in the Puma process (`solid_queue_mode :async`),
# shut down in a process that goes on running, which must not flush as if it were exiting. A process
# that ends with exit, such as a supervisor that `bin/jobs` starts, or a forked one before Solid Queue
# 1.7.2, flushes at exit too, which is harmless. The supervisor of Solid Queue 1.0 to 1.2 has no
# `standalone?`: it always runs on its own, and ends with exit, even the one that Puma's plugin forks,
# so it is left to the flush at exit.
#
# A flush that fails, or the check of whether to flush, is reported, never raised: both run in an
# `ensure`, so an exception would replace the one that shutting the process down raised, and in a
# forked process it would skip the exit! that follows, which Solid Queue calls rather than let Ruby run
# the finalizers of the objects still alive, such as SQLite database handles whose lock a killed thread
# can leave held, deadlocking the exit.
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
        FlushOnShutdown.flush_if_ending(channel, options[:process])
      end

      # Flushes as the process exits once the Solid Queue process that ends it has shut down, and reports
      # a failure, of the flush or of the check, rather than raising it.
      def self.flush_if_ending(channel, process)
        return unless channel.to_s == "shutdown_process" && ends_process?(process)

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
      # knows whether it runs on its own, from Solid Queue 1.3 (before, it ends with exit, which flushes
      # at exit); a process that it supervises runs in a process of its own when it runs in another one
      # than its supervisor, which registers, and so records its pid, before it forks them.
      def self.ends_process?(process)
        return process.respond_to?(:standalone?) && process.standalone? if process.is_a?(::SolidQueue::Supervisor)

        supervisor = process.supervisor if process.respond_to?(:supervisor)
        supervisor.present? && supervisor.pid != ::Process.pid
      end
    end
  end
end

ActiveSupport.on_load(:solid_queue, run_once: true) do
  singleton_class.prepend(RailsSemanticLogger::SolidQueue::FlushOnShutdown)
end
