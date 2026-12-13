require "active_job"

# This subscriber is a reimplementation of Rails' own ActiveJob::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/activejob/lib/active_job/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/activejob/lib/active_job/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/activejob/lib/active_job/log_subscriber.rb
#
# Event coverage by Rails version:
#   7.2 / 8.0: enqueue, enqueue_at, enqueue_all, perform_start, perform,
#              enqueue_retry, retry_stopped, discard
#   8.1 adds (ActiveJob Continuations): interrupt, resume, step_skipped, step_started, step
#
# The Continuation handlers are defined unconditionally. On Rails < 8.1 those notifications are
# never emitted, so the extra methods are simply never invoked.
#
# The job's `arguments` are logged only on the entries of an enqueue and of a perform_start, as Rails
# logs them, and only when the job has arguments and its class logs them (`log_arguments`).
#
# Each message is fixed text that names only the job's class, its queue, or a step: every value that
# Rails writes into its message (the job id, the duration, the exception, the attempts, the wait, the
# cursor, the counts of an enqueue_all) is in the payload instead, named as Rails 8.1's
# ActiveJob::StructuredEventSubscriber names it, or in the entry's own `duration` or `exception`.
#
# When `verbose_enqueue_logs` is on, Rails logs a "↳ source" line, the first frame of the call stack
# that the backtrace cleaner keeps, after each info and error line. This subscriber instead records
# that source as the entry's call site, whatever `SemanticLogger.call_site_level` is. For an enqueue
# it is the code that enqueued the job. A job performed by a worker has no application frame on its
# call stack outside the job itself, so its perform entries get the job's #perform, while its
# Continuation step entries (Rails 8.1+), instrumented inside the job's own perform, get the job's
# line. A job performed inline, such as with `perform_now`, gets the code that performed it.
#
module RailsSemanticLogger
  module ActiveJob
    class LogSubscriber < ::ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      # The application's, as Rails gives its own Active Job log subscriber.
      class_attribute :backtrace_cleaner, default: ::Rails.backtrace_cleaner

      # The highest level at which each event can be logged: :error for an event whose failure is
      # logged as an error, such as a job that raised, though it is logged at :info otherwise. Rails
      # silences some of these below :info, which drops their errors; this subscriber does not.
      LOG_LEVELS = {
        error: %w[enqueue enqueue_at perform retry_stopped discard step],
        info:  %w[enqueue_all perform_start enqueue_retry interrupt resume step_skipped step_started]
      }.flat_map { |level, events| events.map { |event| ["#{event}.active_job", level] } }.to_h.freeze

      def enqueue(event)
        ex = event.payload[:exception_object] || event.payload[:job].enqueue_error

        if ex
          log_with_formatter level: :error, event: event do |fmt|
            {
              message:   "Failed enqueuing #{fmt.job_class} to #{fmt.queue_name}",
              exception: ex,
              payload:   fmt.arguments_payload
            }
          end
        elsif event.payload[:aborted]
          log_with_formatter level: :info, event: event do |fmt|
            {
              message: "Failed enqueuing #{fmt.job_class} to #{fmt.queue_name}, " \
                       "a before_enqueue callback halted the enqueuing execution.",
              payload: fmt.arguments_payload
            }
          end
        else
          log_with_formatter event: event do |fmt|
            {message: "Enqueued #{fmt.job_class} to #{fmt.queue_name}", payload: fmt.arguments_payload}
          end
        end
      end

      # The same entries as an enqueue: the time that the job is scheduled for is its `scheduled_at`.
      def enqueue_at(event)
        enqueue(event)
      end

      def perform_start(event)
        log_with_formatter event: event do |fmt|
          {message: "Performing #{fmt.job_class} from #{fmt.queue_name}", payload: fmt.arguments_payload}
        end
      end

      def perform(event)
        ex = event.payload[:exception_object]
        if ex
          log_with_formatter event: event, level: :error do |fmt|
            {
              message:   "Error performing #{fmt.job_class} from #{fmt.queue_name}",
              exception: ex,
              duration:  event.duration,
              payload:   {gc_time: event.gc_time.round(2)}
            }
          end
        elsif event.payload[:aborted]
          log_with_formatter event: event, level: :error do |fmt|
            {
              message:  "Error performing #{fmt.job_class} from #{fmt.queue_name}: " \
                        "a before_perform callback halted the job execution",
              duration: event.duration,
              payload:  {gc_time: event.gc_time.round(2)}
            }
          end
        else
          log_with_formatter event: event do |fmt|
            {
              message:  "Performed #{fmt.job_class} from #{fmt.queue_name}",
              duration: event.duration,
              payload:  {gc_time: event.gc_time.round(2)}
            }
          end
        end
      end

      def enqueue_retry(event)
        ex   = event.payload[:error]
        wait = event.payload[:wait]

        log_with_formatter level: :info, event: event do |fmt|
          {
            message:   "Retrying #{fmt.job_class}",
            exception: ex,
            payload:   {executions: fmt.executions, wait_seconds: wait.to_i}
          }
        end
      end

      def retry_stopped(event)
        ex = event.payload[:error]

        log_with_formatter level: :error, event: event do |fmt|
          {
            message:   "Stopped retrying #{fmt.job_class}",
            exception: ex,
            payload:   {executions: fmt.executions}
          }
        end
      end

      def discard(event)
        ex = event.payload[:error]

        log_with_formatter level: :error, event: event do |fmt|
          {message: "Discarded #{fmt.job_class}", exception: ex}
        end
      end

      # ActiveJob Continuations (Rails 8.1+)

      # The description names the step and its cursor, such as "at 'import', cursor '42'".
      def interrupt(event)
        log_with_formatter level: :info, event: event do |fmt|
          {
            message: "Interrupted #{fmt.job_class}",
            payload: {description: event.payload[:description], reason: event.payload[:reason]}
          }
        end
      end

      def resume(event)
        log_with_formatter level: :info, event: event do |fmt|
          {
            message: "Resuming #{fmt.job_class}",
            payload: {description: event.payload[:description]}
          }
        end
      end

      def step_skipped(event)
        step = event.payload[:step]

        log_with_formatter level: :info, event: event do |fmt|
          {
            message: "Step '#{step.name}' skipped for #{fmt.job_class}",
            payload: {step: step.name}
          }
        end
      end

      def step_started(event)
        step = event.payload[:step]

        log_with_formatter level: :info, event: event do |fmt|
          {
            message: "Step '#{step.name}' #{step.resumed? ? 'resumed' : 'started'} for #{fmt.job_class}",
            payload: {step: step.name, cursor: step.cursor, resumed: step.resumed?}
          }
        end
      end

      def step(event)
        step        = event.payload[:step]
        ex          = event.payload[:exception_object]
        interrupted = event.payload[:interrupted]
        payload     = {step: step.name, cursor: step.cursor, gc_time: event.gc_time.round(2)}
        payload[:interrupted] = true if interrupted

        if interrupted
          log_with_formatter level: :info, event: event do |fmt|
            {
              message:  "Step '#{step.name}' interrupted for #{fmt.job_class}",
              payload:  payload,
              duration: event.duration
            }
          end
        elsif ex
          log_with_formatter level: :error, event: event do |fmt|
            {
              message:   "Error during step '#{step.name}' for #{fmt.job_class}",
              exception: ex,
              payload:   payload,
              duration:  event.duration
            }
          end
        else
          log_with_formatter level: :info, event: event do |fmt|
            {
              message:  "Step '#{step.name}' completed for #{fmt.job_class}",
              payload:  payload,
              duration: event.duration
            }
          end
        end
      end

      # The counts are in the payload, not the message: `job_count` jobs, of which `enqueued_count`
      # were enqueued and `failed_enqueue_count` were not, with `job_classes` the count of each class
      # of every job, and `enqueued_classes`, as Rails 8.1 names it, that of each class of the jobs
      # that were enqueued.
      def enqueue_all(event)
        return unless logger.info?

        jobs           = event.payload[:jobs]
        enqueued_count = event.payload[:enqueued_count].to_i
        adapter_name   = ::ActiveJob.adapter_name(event.payload[:adapter])
        failed_count   = jobs.size - enqueued_count

        # Chooses the message as Rails does, from whether any job is marked `successfully_enqueued?`,
        # while the counts come from the adapter's `enqueued_count`, so an adapter that enqueues jobs
        # without marking them gets "Failed enqueuing jobs" with a non-zero `enqueued_count`.
        message =
          if failed_count.zero?
            "Enqueued jobs to #{adapter_name}"
          elsif jobs.any?(&:successfully_enqueued?)
            "Failed enqueuing some jobs to #{adapter_name}"
          else
            "Failed enqueuing jobs to #{adapter_name}"
          end

        payload = {
          event_name:           event.name,
          adapter:              adapter_name,
          job_count:            jobs.size,
          enqueued_count:       enqueued_count,
          failed_enqueue_count: failed_count,
          job_classes:          jobs.map { |job| job.class.name }.tally,
          enqueued_classes:     enqueued_classes(jobs, enqueued_count)
        }
        # No call site when no application code enqueued the jobs, rather than Active Support's frame.
        call_site = application_frame(:info)&.call_site || false

        logger.info(message: message, payload: payload, call_site: call_site)
      end

      private

      # Every job when all were enqueued, as Rails 8.1 counts them, since an adapter need not mark each
      # job that it enqueued as successfully_enqueued.
      def enqueued_classes(jobs, enqueued_count)
        jobs.filter_map { |job| job.class.name if jobs.size == enqueued_count || job.successfully_enqueued? }.tally
      end

      class EventFormatter
        def initialize(event:)
          @event = event
        end

        # The job's class, which each message names. Each message adds the queue where Rails' does:
        # "to" it for an enqueue, "from" it for a perform, and none otherwise.
        def job_class
          job.class.name
        end

        # Standard payload shared by every event. enqueued_at, scheduled_at and aborted are only
        # present when applicable (the job has been enqueued, was scheduled, or a callback halted it),
        # so that handlers that do not have them never emit blank keys.
        #
        # provider_job_id, the id that the queue adapter gives the job, is a String, as Sidekiq's is,
        # where Solid Queue and Delayed Job give an Integer, so that a store that maps the fields of
        # every entry to one type each accepts it whatever the adapter.
        def payload
          {}.tap do |h|
            h[:event_name]      = event.name
            h[:adapter]         = adapter_name
            h[:queue]           = job.queue_name
            h[:job_class]       = job_class
            h[:job_id]          = job.job_id
            h[:provider_job_id] = job.provider_job_id&.to_s
            h[:enqueued_at]     = job.enqueued_at if job.respond_to?(:enqueued_at) && job.enqueued_at.present?
            h[:scheduled_at]    = scheduled_at if job.scheduled_at
            h[:aborted]         = true if event.payload[:aborted]
          end
        end

        # The job's `arguments`, for the entries that log them, when the job has arguments and its
        # class logs them, as Rails' `log_arguments`. Otherwise nothing, rather than a blank key.
        def arguments_payload
          return {} unless job.class.log_arguments? && job.arguments.any?

          {arguments: RailsSemanticLogger::LoggedArguments.json(job.arguments)}
        end

        def queue_name
          adapter_name + "(#{job.queue_name})"
        end

        # To the nanosecond, as Active Job serializes it, so that the entries of the job's perform show
        # the same time. The time that Active Job computes from a wait, such as `wait: 1.second`, has a
        # Rational fraction that a text formatter prints as such, as in
        # "2026-11-25 20:12:19 25987828349485859949/70368744177664000000 UTC".
        def scheduled_at
          Time.at(job.scheduled_at).utc.floor(9)
        end

        def executions
          job.executions
        end

        private

        attr_reader :event

        def job
          event.payload[:job]
        end

        def adapter_name
          ::ActiveJob.adapter_name(event.payload[:adapter])
        end
      end

      # Builds the structured log entry for an event. The block is given an EventFormatter and
      # returns a hash with :message, an optional :exception, an optional :duration, the entry's own
      # field, in milliseconds, and an optional :payload of extra fields. Those extra fields are
      # merged on top of the formatter's standard payload, so handlers can add event-specific keys
      # (executions, wait_seconds, step, ...) without each having to rebuild the common job payload.
      # Builds nothing when the logger would not log the entry.
      def log_with_formatter(event:, level: :info)
        return unless logger.public_send(:"#{level}?")

        fmt   = EventFormatter.new(event: event)
        msg   = yield fmt
        extra = msg.delete(:payload) || {}
        frame = application_frame(level)
        logger.public_send(
          level,
          **msg,
          payload:   fmt.payload.merge(extra),
          call_site: call_site(frame, event, level)
        )
      end

      # Returns [ApplicationFrame|nil] the application code behind an entry logged at the level, such as
      # the code that enqueued or performed the job, when the entry records a call site. nil when it
      # records none.
      def application_frame(level)
        RailsSemanticLogger::ApplicationFrame.on_stack(backtrace_cleaner) if call_site?(level)
      end

      # Whether an entry at the level records a call site: for info and error entries while
      # `ActiveJob.verbose_enqueue_logs` is on (where Rails logs its "↳ source" line) and the logger
      # logs at the level; otherwise as `RailsSemanticLogger.call_site?` decides.
      def call_site?(level)
        verbose = ::ActiveJob.verbose_enqueue_logs && %i[info error].include?(level) && logger.public_send(:"#{level}?")
        verbose || RailsSemanticLogger.call_site?(logger, level)
      end

      # Returns the call site of an entry logged at the level about the event's job, or nil when it
      # records none: the application code behind it, such as the code that called perform_now, else
      # the job's #perform, as for a job performed from its queue, else false, so that the entry records
      # no call site rather than Active Support's frame.
      def call_site(frame, event, level)
        return unless call_site?(level)

        job = event.payload[:job]
        frame&.call_site || (job && RailsSemanticLogger.method_call_site(job.class, :perform)) || false
      end

      def logger
        ::ActiveJob::Base.logger
      end

      def log_level_of(name)
        LOG_LEVELS[name]
      end
    end
  end
end
