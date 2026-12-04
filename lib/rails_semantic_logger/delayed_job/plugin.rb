module RailsSemanticLogger
  module DelayedJob
    # Delayed Job's own extension point: the callbacks of a worker's lifecycle. The engine adds it to
    # Delayed::Worker.plugins when Delayed Job is loaded, before the application's initializers, so that
    # its `perform` callback wraps those of the plugins that the application adds, and the named tags of
    # the job cover what they log.
    #
    # `perform` wraps the whole of a job's run, from before the worker logs that it runs the job until it
    # has rescheduled, destroyed, or failed it, so JobLogger logs the run there. `failure` runs inside it
    # when Delayed Job gives up on the job, whether the job failed as many times as it may or its payload
    # could not be loaded, which no other callback reports. `error` is not used: it reports a failure
    # without its exception, which the job keeps as its `error` once the run ends.
    class Plugin < ::Delayed::Plugin
      callbacks do |lifecycle|
        lifecycle.around(:perform) do |worker, job, &block|
          JobLogger.perform(worker, job) { block.call(worker, job) }
        end

        lifecycle.before(:failure) do |_worker, job|
          JobLogger.current(job)&.failed_permanently
        end
      end
    end
  end
end
