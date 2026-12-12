module RailsSemanticLogger
  module Metrics
    # Records the metrics of Active Job. Enqueuing and performing a job follow OpenTelemetry's
    # messaging conventions, with `active_job` as the messaging system, as OpenTelemetry's
    # active_job instrumentation names it. The rest has no convention, so it is named under
    # `rails.active_job`, as the metrics of every other Rails component are under `rails.<component>`,
    # never under OpenTelemetry's `messaging`. So are the job's class and adapter, as the conventions
    # require of an attribute specific to one system.
    #
    # A job that Active Job runs on Sidekiq or Delayed Job is also recorded by that system's job
    # logger, under the messaging system `sidekiq` or `delayed_job`: sum one system or the other,
    # never both.
    class ActiveJob < Subscriber
      # The logger of Active Job, whose name is the meter of its metrics.
      def self.logger
        ::ActiveJob::Base.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[
        messaging.system.name messaging.destination.name messaging.operation.name messaging.operation.type
        rails.active_job.job.class rails.active_job.adapter.name rails.active_job.step.name
        rails.active_job.step.interrupted error.type
      ].freeze

      SYSTEM = "active_job".freeze

      # Counts each message that a producer attempted to send, with an error.type when it failed.
      SENT_MESSAGES = "messaging.client.sent.messages".freeze

      # The error.type of a job that was not enqueued, for a reason that the adapter did not give.
      FAILED = "failed".freeze

      def enqueue(event)
        enqueued("enqueue", event)
      end

      def enqueue_at(event)
        enqueued("enqueue_at", event)
      end

      # Several jobs enqueued at once, with perform_all_later.
      def enqueue_all(event)
        payload = event.payload
        jobs    = payload[:jobs] || []
        error   = payload[:exception_object]
        count   = payload[:enqueued_count].to_i
        sent    = sent_jobs(jobs, count, error)
        if sent
          count_attempts(jobs, sent, error)
        else
          count_unmarked(jobs, count)
        end

        dimensions = operation_dimensions("enqueue_all", "send")
        dimensions["rails.active_job.adapter.name"] = adapter_name(payload[:adapter]) if payload[:adapter]
        failure = enqueue_all_failure(jobs, sent ? sent.size : count, error)
        dimensions["error.type"] = failure if failure
        time("messaging.client.operation.duration", event, dimensions)
      end

      # How long the job waited in its queue: from when it was due, the later of the time it was
      # scheduled for and when it was last enqueued, until it started. No convention covers it.
      #
      # Only a job taken from a queue has enqueued_at: one performed at once, even with a wait, never
      # waited in a queue.
      def perform_start(event)
        job = event.payload[:job]
        return unless job.enqueued_at

        due = [to_time(job.scheduled_at), to_time(job.enqueued_at)].compact.max
        return unless due

        record_duration("rails.active_job.queue.duration", [(Time.now - due) * 1000, 0].max, job_dimensions(job))
      end

      def perform(event)
        payload    = event.payload
        dimensions = job_dimensions(payload[:job]).merge("messaging.operation.name" => "process")
        failure = failure_type(payload[:exception_object], payload[:aborted])
        dimensions["error.type"] = failure if failure
        time("messaging.process.duration", event, dimensions)
      end

      # A retry of a job that raised: enqueued by retry_on, or retry_job(error:). Active Job also enqueues
      # a continuation again through retry_job, without an error, when it was interrupted, or raised
      # once it had advanced: that is not a retry. Its interrupts and resumes are counted, and the step
      # that raised has an error.type.
      def enqueue_retry(event)
        return unless event.payload[:error]

        increment("rails.active_job.retries", "{retry}", failure_dimensions(event.payload))
      end

      def retry_stopped(event)
        increment("rails.active_job.exhausted_retries", "{job}", failure_dimensions(event.payload))
      end

      def discard(event)
        increment("rails.active_job.discards", "{job}", failure_dimensions(event.payload))
      end

      # Continuations (Rails 8.1+).
      def interrupt(event)
        increment("rails.active_job.interrupts", "{interrupt}", job_dimensions(event.payload[:job]))
      end

      def resume(event)
        increment("rails.active_job.resumes", "{resume}", job_dimensions(event.payload[:job]))
      end

      def step(event)
        payload    = event.payload
        dimensions = job_dimensions(payload[:job])
        dimensions["rails.active_job.step.name"]        = payload[:step].name.to_s if payload[:step]
        dimensions["rails.active_job.step.interrupted"] = payload[:interrupted] == true
        # An interrupted step raises Interrupt through the instrumentation, which is not a failure.
        error = payload[:exception_object] unless payload[:interrupted]
        dimensions["error.type"] = error_type(error) if error
        time("rails.active_job.step.duration", event, dimensions)
      end

      private

      # Counts the attempt to send the job, and times it:
      # - A job marked as enqueued was sent, even when a callback then raised. The time has its error.type.
      # - Otherwise, one with an error failed. One that a callback raised for, before it was sent, cannot
      #   be told apart from one that the adapter raised for, so it is counted too.
      # - Any other was never sent, as a callback halted or skipped it, so it is only timed.
      #
      # Before Rails 8.1, a job deferred until its transaction commits is marked, and its event ends,
      # when it is deferred, so it is counted as sent whatever happens later.
      def enqueued(operation, event)
        payload = event.payload
        job     = payload[:job]
        error   = enqueue_error(payload)
        if job.successfully_enqueued?
          count_sends(job_dimensions(job), operation, 1)
        elsif error
          count_sends(job_dimensions(job), operation, 1, error_type(error))
        end

        dimensions = job_dimensions(job).merge(operation_dimensions(operation, "send"))
        dimensions["rails.active_job.adapter.name"] = adapter_name(payload[:adapter]) if payload[:adapter]
        failure = failure_type(error, payload[:aborted])
        dimensions["error.type"] = failure if failure
        time("messaging.client.operation.duration", event, dimensions)
      end

      def job_dimensions(job)
        {
          "messaging.system.name"      => SYSTEM,
          "messaging.destination.name" => job.queue_name.to_s,
          "rails.active_job.job.class" => class_name(job.class)
        }
      end

      def operation_dimensions(operation, type)
        {
          "messaging.system.name"    => SYSTEM,
          "messaging.operation.name" => operation,
          "messaging.operation.type" => type
        }
      end

      def failure_dimensions(payload)
        dimensions = job_dimensions(payload[:job])
        dimensions["error.type"] = error_type(payload[:error]) if payload[:error]
        dimensions
      end

      # The exception's error.type, or "aborted" when a callback halted the job.
      def failure_type(exception, aborted)
        return error_type(exception) if exception

        "aborted" if aborted
      end

      # The error.type of enqueue_all: the exception it raised, "failed" when no job was enqueued, and
      # "partial" when only some were.
      def enqueue_all_failure(jobs, enqueued, error)
        return error_type(error) if error
        return if enqueued >= jobs.size

        enqueued.zero? ? FAILED : "partial"
      end

      # Adds `count` attempts to send a message with `operation`, which failed when there is an error_type.
      def count_sends(dimensions, operation, count, error_type = nil)
        dimensions = dimensions.merge("messaging.operation.name" => operation)
        dimensions["error.type"] = error_type if error_type
        increment(SENT_MESSAGES, "{message}", dimensions, count)
      end

      # Counts the jobs of enqueue_all when it is known which were sent: the rest failed. When it raised,
      # which of those not marked it had yet to attempt, or had sent, is not known, so all of them are
      # counted as failed.
      #
      # A job that was given to an earlier enqueue may keep the mark or the enqueue_error of that one,
      # which the event cannot tell from those of this one.
      def count_attempts(jobs, sent, error)
        sent.group_by { |job| job_dimensions(job) }.each do |dimensions, group|
          count_sends(dimensions, "enqueue_all", group.size)
        end
        failed = (jobs - sent).group_by { |job| [job_dimensions(job), failed_job_type(job, error)] }
        failed.each do |(dimensions, failure), group|
          count_sends(dimensions, "enqueue_all", group.size, failure)
        end
      end

      # An adapter that enqueues jobs all at once, as Sidekiq's does, returns how many it enqueued and
      # marks none, so when it enqueued only some, which ones is not known: both those and the ones that
      # failed are counted by the jobs' queue and class when all share them, else by the system alone.
      def count_unmarked(jobs, count)
        groups     = jobs.map { |job| job_dimensions(job) }.uniq
        dimensions = groups.size == 1 ? groups.first : {"messaging.system.name" => SYSTEM}
        failed     = jobs.size - count
        count_sends(dimensions, "enqueue_all", count) if count.positive?
        count_sends(dimensions, "enqueue_all", failed, FAILED) if failed.positive?
      end

      # The error.type of a job that enqueue_all did not send: that of its own error, else that of the
      # exception that enqueue_all raised.
      def failed_job_type(job, error)
        error = job.enqueue_error || error
        error ? error_type(error) : FAILED
      end

      # Rails reports an enqueue failure either as the event's exception or as the job's enqueue_error.
      # The job's is read only when it was neither enqueued nor halted: before Rails 8.1, it keeps the
      # enqueue_error of an earlier attempt when the same job is enqueued again. So one that a callback
      # skips, which is not halted, then counts as failed.
      def enqueue_error(payload)
        return payload[:exception_object] if payload[:exception_object]

        job = payload[:job]
        job.enqueue_error unless payload[:aborted] || job.successfully_enqueued?
      end

      # The jobs that enqueue_all sent, when it is known which: all of them when the adapter enqueued as
      # many as it was given, otherwise those marked as enqueued, or those without an enqueue_error of
      # their own, whichever agrees with the adapter's count.
      #
      # Nil when neither does: an adapter that enqueues them all at once, as Sidekiq's does, marks none
      # and gives no errors, and a job enqueued before keeps its mark.
      def sent_jobs(jobs, enqueued_count, error)
        return jobs if error.nil? && enqueued_count == jobs.size

        marked = jobs.select(&:successfully_enqueued?)
        return marked if error || marked.size == enqueued_count

        without_error = jobs.reject(&:enqueue_error)
        without_error if without_error.size == enqueued_count
      end

      # A time Active Job holds as a Time, a Date (wait_until: Date.tomorrow), or seconds since the epoch.
      def to_time(value)
        case value
        when Numeric then Time.at(value)
        when nil then nil
        else value.to_time
        end
      end

      def adapter_name(adapter)
        ::ActiveJob.adapter_name(adapter)
      end
    end
  end
end
