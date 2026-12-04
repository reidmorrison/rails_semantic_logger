# Records the application code behind each entry that a text log subscriber logs, rather than the
# subscriber itself.
#
# Semantic Logger records as an entry's call site the first frame outside Semantic Logger, which for an
# entry that a log subscriber logs is the subscriber's own code, such as Active Support's
# `log_subscriber.rb:158 ActiveSupport::LogSubscriber#info`. This gem's subscribers supply the call site of
# each entry, but Rails' own text subscribers, which log while `config.rails_semantic_logger.semantic` is
# false, and the subscribers of other gems, do not. Each entry they log through a subscriber's level
# methods (`debug`, `info`, ...) instead records the application's frame on the stack (see
# RailsSemanticLogger::ApplicationFrame.on_stack), such as the template that ran a query, or none.
#
# Rails also logs four entries by calling the logger itself, which are patched one by one: Active
# Record's query source line (`↳ app/views/...`), Active Job's enqueue source line, Action View's
# "Rendering" lines (up to Rails 8.1), and the "Started" line of Rails::Rack::Logger, which, as that of
# this gem's own Rack::Logger, records none.
module RailsSemanticLogger
  module Extensions
    module ActiveSupport
      module LogSubscriber
        # Not `unknown`, which stays Active Support's own, as a Semantic Logger logger has no such level.
        LEVELS = %i[debug info warn error fatal].freeze

        # Logs the text at the level through the subscriber's logger, with the call site of the
        # application code on the stack. A logger that is not Semantic Logger's, which only another gem's
        # subscriber can have, and a message that is not text, log as Active Support logs them, as does
        # an entry that records no call site (see RailsSemanticLogger.call_site?).
        def self.log(logger, level, progname, &)
          unless logger.is_a?(SemanticLogger::Base) && (progname.nil? || progname.is_a?(String)) &&
                 RailsSemanticLogger.call_site?(logger, level)
            return logger.public_send(level, progname, &)
          end

          if progname.nil?
            logger.public_send(level, call_site: application_call_site, &)
          else
            logger.public_send(level, progname, call_site: application_call_site, &)
          end
        end

        # Returns the call site of the application code on the stack, or false when there is none, so
        # that the entry records no call site rather than Rails' frame that logged it.
        def self.application_call_site
          ApplicationFrame.on_stack(::Rails.backtrace_cleaner).call_site || false
        end

        LEVELS.each do |level|
          define_method(level) do |progname = nil, &block|
            LogSubscriber.log(logger, level, progname, &block) if logger
          end
        end

        # Active Support's level methods are private up to Rails 8.1, and public from Rails 8.2, where
        # ActiveSupport::ColorizeLogging defines them.
        private(*LEVELS) if ::ActiveSupport::LogSubscriber.private_method_defined?(:info)
      end

      # Active Record's line that names the application code behind a query, with verbose_query_logs.
      module QuerySource
        private

        def log_query_source
          source = query_source_location
          LogSubscriber.log(logger, :debug, "  ↳ #{source}") if source
        end
      end

      # Active Job's line that names the application code that enqueued a job, with verbose_enqueue_logs.
      module EnqueueSource
        private

        def log_enqueue_source
          # Rails 7.2 finds the source in the frames it is given, Rails 8.0 and later on the stack.
          source =
            if respond_to?(:enqueue_source_location, true)
              enqueue_source_location
            else
              extract_enqueue_source_location(caller)
            end
          LogSubscriber.log(logger, :info, "↳ #{source}") if source
        end
      end

      # The "Rendering" lines of Action View up to Rails 8.1, from ActionView::LogSubscriber::Start.
      module RenderStart
        def start(name, _id, payload)
          return unless logger

          qualifier =
            if name == "render_template.action_view"
              ""
            elsif name == "render_layout.action_view"
              "layout "
            end
          return unless qualifier

          LogSubscriber.log(logger, :debug, nil) do
            message = "  Rendering #{qualifier}#{from_rails_root(payload[:identifier])}"
            message << " within #{from_rails_root(payload[:layout])}" if payload[:layout]
            message
          end
        end
      end

      # Rails::Rack::Logger#call_app, as in Rails 7.2 to 8.2, logging its "Started" line without a call site.
      module RackLogger
        private

        def call_app(request, env)
          logger_tag_pop_count = env["rails.rack_logger_tag_count"]

          instrumenter = ::ActiveSupport::Notifications.instrumenter
          handle       = instrumenter.build_handle("request.action_dispatch", {request: request})
          handle.start

          logger.info(call_site: false) { started_request_message(request) }
          status, headers, body = response = @app.call(env)
          body = ::Rack::BodyProxy.new(body) { finish_request_instrumentation(handle, logger_tag_pop_count) }

          if response.frozen?
            [status, headers, body]
          else
            response[2] = body
            response
          end
        rescue Exception # rubocop:disable Lint/RescueException
          finish_request_instrumentation(handle, logger_tag_pop_count)
          raise
        end
      end
    end
  end
end

ActiveSupport::LogSubscriber.prepend(RailsSemanticLogger::Extensions::ActiveSupport::LogSubscriber)
# Rails 8.2 feeds its text subscribers from the event reporter.
if defined?(ActiveSupport::EventReporter::LogSubscriber)
  ActiveSupport::EventReporter::LogSubscriber.prepend(RailsSemanticLogger::Extensions::ActiveSupport::LogSubscriber)
end
Rails::Rack::Logger.prepend(RailsSemanticLogger::Extensions::ActiveSupport::RackLogger) if defined?(Rails::Rack::Logger)

ActiveSupport.on_load(:active_record, run_once: true) do
  if ActiveRecord::LogSubscriber.private_method_defined?(:log_query_source) ||
     ActiveRecord::LogSubscriber.method_defined?(:log_query_source)
    ActiveRecord::LogSubscriber.prepend(RailsSemanticLogger::Extensions::ActiveSupport::QuerySource)
  end
end

ActiveSupport.on_load(:active_job, run_once: true) do
  if ActiveJob::LogSubscriber.private_method_defined?(:log_enqueue_source) ||
     ActiveJob::LogSubscriber.method_defined?(:log_enqueue_source)
    ActiveJob::LogSubscriber.prepend(RailsSemanticLogger::Extensions::ActiveSupport::EnqueueSource)
  end
end

ActiveSupport.on_load(:action_view, run_once: true) do
  if defined?(ActionView::LogSubscriber::Start)
    ActionView::LogSubscriber::Start.prepend(RailsSemanticLogger::Extensions::ActiveSupport::RenderStart)
  end
end
