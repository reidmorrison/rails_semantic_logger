require "rails"
require "rails_semantic_logger/options"

module RailsSemanticLogger
  class Engine < ::Rails::Engine
    # Make Semantic Logger, and this gem's options, available in the Rails application's config.
    #
    # Example: log to MongoDB in development, in config/environments/development.rb:
    #
    #   Rails.application.configure do
    #     config.rails_semantic_logger.appenders do |appenders|
    #       appenders.add(appender: SemanticLogger::Appender::MongoDB.new(uri: "mongodb://127.0.0.1:27017/test"))
    #     end
    #   end
    config.semantic_logger = ::SemanticLogger

    # The one logger that the engine gives Bugsnag, which it assigns twice: from its before_initialize
    # hook, and from an initializer that runs after Bugsnag's own (see below).
    def self.bugsnag_logger
      @bugsnag_logger ||= SemanticLogger[::Bugsnag]
    end

    config.rails_semantic_logger = RailsSemanticLogger::Options.new

    # Clean the backtraces of logged exceptions with the application's backtrace cleaner, as Rails'
    # own log does: only the application's frames, relative to Rails.root, honoring the silencers in
    # config/initializers/backtrace_silencers.rb, and every frame when BACKTRACE is set. For an
    # exception with no application frames, the framework's frames, filtered by the cleaner (see
    # RailsSemanticLogger::BacktraceCleaner).
    #
    # Assigned before the application's configuration is read, so that the application can choose
    # another cleaner, or none, with `config.semantic_logger.backtrace_cleaner = ...` in
    # config/application.rb or config/environments/*.rb.
    #
    # In development, also record where each entry was logged, at every level: the file, line, and
    # method of the code behind it. Assigned before the application's configuration is read, so that
    # the application can choose another level, or turn it off, with
    # `config.semantic_logger.call_site_level = nil` in config/application.rb,
    # config/environments/development.rb, or an initializer. Rails' verbose_*_logs options, which a
    # new application turns on in development, still record the call sites of their entries.
    config.before_configuration do
      ::SemanticLogger.backtrace_cleaner = RailsSemanticLogger::BacktraceCleaner.new(::Rails.backtrace_cleaner)
      RailsSemanticLogger.record_call_sites_in_development(::Rails.env)
    end

    # Register this gem's deprecator with the application so that the standard Rails
    # deprecation settings govern it: `config.active_support.report_deprecations`,
    # `config.active_support.deprecation`, and
    # `Rails.application.deprecators[:rails_semantic_logger]`. Rails' own
    # `active_support.deprecation_behavior` initializer only reaches deprecators in
    # that collection.
    #
    # Runs before the environment file is read so that an application can also reach
    # the deprecator by name from `config/environments/*.rb`.
    initializer "rails_semantic_logger.deprecator", before: :load_environment_config do |app|
      app.deprecators[:rails_semantic_logger] = RailsSemanticLogger.deprecator
    end

    # Replace Rails' :initialize_logger bootstrap initializer with one of the same name, so that Rails'
    # bootstrap initializers that run after it, and any initializer declared relative to it, still
    # run after it.
    Rails::Application::Bootstrap.initializers.delete_if { |i| i.name == :initialize_logger }

    initializer :initialize_logger, group: :all do
      config = Rails.application.config

      # Set the default log level based on the Rails config
      SemanticLogger.default_level = config.log_level

      # This gem's Rack logger in the place of Rails'. Rails reads `config.log_tags` for its own as it
      # builds the middleware stack, once config/initializers have run, so this one reads them then too,
      # from the block. The swap is recorded now, as before, so that config/initializers can still insert
      # a middleware next to RailsSemanticLogger::Rack::Logger.
      if defined?(Rails::Rack::Logger) && config.rails_semantic_logger.semantic
        config.middleware.swap(Rails::Rack::Logger, RailsSemanticLogger::Rack::Logger) { config.log_tags }
      end

      # Time every request for http.server.request.duration. First in the stack, so that it sees every
      # request, and since an application can delete any other middleware.
      if config.rails_semantic_logger.metrics
        RailsSemanticLogger::Metrics.declare_dimension_keys
        config.middleware.unshift(RailsSemanticLogger::Rack::Metrics)

        # The metrics of each Rails component, recorded whatever is logged. Decided here, with the
        # middleware, so that the setting is read once, when the logger is initialized.
        solid_queue        = config.rails_semantic_logger.replace_solid_queue_logger
        solid_queue_queues = solid_queue && config.rails_semantic_logger.solid_queue_queue_depth
        config.after_initialize do
          RailsSemanticLogger::Metrics.attach(solid_queue: solid_queue, solid_queue_queues: solid_queue_queues)
        end

        # The MongoDB driver's commands, of every client. Subscribed now, rather than once the
        # application has initialized, since the driver gives a client only the subscribers it has when
        # it creates the client, which an initializer can do. A client created earlier records none.
        RailsSemanticLogger::Metrics::Mongo.attach if defined?(::Mongo::Monitoring::Global)

        # The Action Cable server, which reports itself as it is built. Attached now, rather than once the
        # application has initialized, since an initializer can build it (`ActionCable.server.config`).
        RailsSemanticLogger::Metrics::ActionCableServer.attach
      end

      # A logger that the application assigned to config.logger is ignored: Semantic Logger writes
      # to the appenders declared, or to the default log file.
      Rails.logger = config.logger = RailsSemanticLogger.create_logger(config)

      # Logger and init-time appenders are now built; settings read above no
      # longer take effect, so flag late changes (e.g. from config/initializers).
      config.rails_semantic_logger.logger_initialized!

      # Replace Rails loggers
      %i[active_record action_controller action_mailer action_view].each do |name|
        ActiveSupport.on_load(name) { include SemanticLogger::Loggable }
      end
      ActiveSupport.on_load(:action_cable) { self.logger = SemanticLogger[::ActionCable] }

      # The cache store has no logger: give it one of its own name, through which its entries are logged
      # and its metrics recorded. Rails logs a line for every cache operation at :debug once a store has
      # a logger, which this one logs at :trace, so that they appear only when asked for, as they did
      # not before; its errors are logged as they are.
      ActiveSupport::Cache::Store.logger ||= SemanticLogger::DebugAsTraceLogger.new("ActiveSupport::Cache::Store")
    end

    # Rails gives Action Controller and Active Job Rails.logger as each loads, from hooks that its
    # initializers register: Action Controller's `action_controller.set_configs`, and Active Job's
    # `active_job.logger`, whose logger `active_job.set_configs` replaces by one the application
    # configured. Give each a logger of its own name instead, from a hook registered after those, so
    # that it runs after them, and before the application's initializers: the one instance through
    # which its entries are logged, whose level silences them, and its metrics recorded. Named by a
    # String, and set as each loads, so that no framework is loaded before the application has
    # initialized. Action Controller's API controllers share it.
    initializer "rails_semantic_logger.action_controller_logger",
                after: "action_controller.set_configs", before: :load_config_initializers do
      RailsSemanticLogger.give_logger(:action_controller, SemanticLogger["ActionController::Base"])
    end

    initializer "rails_semantic_logger.active_job_logger",
                after: "active_job.set_configs", before: :load_config_initializers do
      RailsSemanticLogger.give_logger(:active_job, SemanticLogger["ActiveJob::Base"])
    end

    # Rails gives ActiveStorage.logger config.active_storage.logger, else Rails.logger, from an
    # after_initialize hook of Active Storage's engine. Give it a logger of its own name
    # instead, unless the application configured one, through config.active_storage.logger, which
    # Active Storage owns and reads: the one instance through which its entries are logged, whose
    # level silences them, and its metrics recorded. Set after the environment's configuration has
    # been read, which may configure it, and before the application's initializers, which may
    # configure it too. A logger that the application configures must be a Semantic Logger one, as
    # Active Storage's log entries and metrics go through it. Only when Active Storage's engine is
    # loaded, which loads none of Active Storage's models or services.
    initializer "rails_semantic_logger.active_storage_logger", before: :load_config_initializers do |app|
      app.config.active_storage.logger ||= SemanticLogger["ActiveStorage"] if defined?(::ActiveStorage::Engine)
    end

    # Bugsnag's railtie gives Bugsnag Rails.logger from a before_initialize hook, which runs after the
    # engine's when Bugsnag is listed after this gem. Give it the engine's instance again once every
    # before_initialize hook has run, and before the application's initializers, so that what they set
    # on Bugsnag's logger, such as its level, or another logger that they give Bugsnag, is kept.
    initializer "rails_semantic_logger.bugsnag_logger", before: :load_config_initializers do
      if defined?(::Bugsnag)
        ::Bugsnag.configure(false) { |bugsnag_config| bugsnag_config.logger = RailsSemanticLogger::Engine.bugsnag_logger }
      end
    end

    # Run by Rails' bootstrap_hook initializer: after this gem's :initialize_logger and the environment's
    # configuration, and before the application's config/initializers. Most railtie initializers run
    # after it, but not those that must run before it, such as those that set each engine's load paths,
    # nor those that they depend on, such as Action Mailer's action_mailer.logger.
    config.before_initialize do
      if config.respond_to?(:assets) && defined?(Rails::Rack::Logger) && config.rails_semantic_logger.semantic
        config.rails_semantic_logger.quiet_assets = true if config.assets.quiet

        # Otherwise Sprockets can't find the Rails::Rack::Logger middleware
        config.assets.quiet = false
      end

      # Replace the Mongo Loggers
      if defined?(::Mongoid)
        require "rails_semantic_logger/extensions/mongoid/config"
        ::Mongoid.logger = SemanticLogger[::Mongoid]
      end
      ::Moped.logger         = SemanticLogger[::Moped] if defined?(::Moped)
      ::Mongo::Logger.logger = SemanticLogger[::Mongo] if defined?(::Mongo::Logger)

      # Log each command of the MongoDB driver as a structured entry, in place of the driver's text, for
      # every client that logs through Mongo::Logger.logger, those already created included. With a
      # driver too old to give it what it logs, the driver's text is left alone.
      if config.rails_semantic_logger.semantic && defined?(::Mongo::Monitoring::CommandLogSubscriber)
        RailsSemanticLogger::Mongo::CommandLog.attach
      end

      # Replace the Resque Logger
      Resque.logger = SemanticLogger[Resque] if defined?(Resque) && Resque.respond_to?(:logger=)

      # Replace the Sidekiq logger
      if config.rails_semantic_logger.replace_sidekiq_logger && defined?(::Sidekiq)
        # One instance, whichever of the blocks below Sidekiq runs.
        sidekiq_logger = ::SemanticLogger[::Sidekiq]

        ::Sidekiq.configure_client do |config|
          config.logger = sidekiq_logger
        end

        ::Sidekiq.configure_server do |config|
          config.logger       = sidekiq_logger
          config[:job_logger] = RailsSemanticLogger::Sidekiq::JobLogger
          RailsSemanticLogger::Sidekiq::JobLogger.metrics = Rails.application.config.rails_semantic_logger.metrics

          # The depth and latency of Sidekiq's queues, which read Redis, from each Sidekiq process.
          options = Rails.application.config.rails_semantic_logger
          RailsSemanticLogger::Metrics::SidekiqQueues.attach(config) if options.metrics && options.sidekiq_queue_depth

          # The server appenders, unless an earlier call in this process added them (see
          # RailsSemanticLogger.add_server_appenders).
          RailsSemanticLogger.add_server_appenders

          # Replace default error handler when present
          existing = RailsSemanticLogger::Sidekiq::Defaults.delete_default_error_handler(config.error_handlers)
          config.error_handlers << RailsSemanticLogger::Sidekiq::Defaults::ERROR_HANDLER if existing
        end

        ::Sidekiq::Job.singleton_class.prepend(RailsSemanticLogger::Sidekiq::Loggable)
      end

      # Replace the SolidQueue logger
      if config.rails_semantic_logger.replace_solid_queue_logger &&
         defined?(::SolidQueue) && ::SolidQueue.respond_to?(:logger=)
        ::SolidQueue.logger = SemanticLogger[::SolidQueue]
      end

      # Replace the Delayed Job logger, and log each job that a worker runs, and what the worker logs,
      # as structured entries, recording the job metrics through that logger. Registered before the
      # application's initializers, so that the plugins they add run inside the job's named tags.
      if config.rails_semantic_logger.replace_delayed_job_logger && defined?(::Delayed::Worker)
        ::Delayed::Worker.logger = SemanticLogger[::Delayed::Worker]
        RailsSemanticLogger::DelayedJob::JobLogger.metrics = config.rails_semantic_logger.metrics
        ::Delayed::Worker.plugins << RailsSemanticLogger::DelayedJob::Plugin
        ::Delayed::Worker.prepend(RailsSemanticLogger::DelayedJob::Worker)
      end

      # Replace the Bugsnag logger now, as Bugsnag logs during boot, such as about its API key from its
      # own after_initialize hook. Bugsnag's railtie may give it Rails.logger after this hook, so the
      # initializer above assigns it again.
      if defined?(Bugsnag)
        Bugsnag.configure(false) { |bugsnag_config| bugsnag_config.logger = RailsSemanticLogger::Engine.bugsnag_logger }
      end

      # Set the IOStreams PGP logger
      if defined?(IOStreams)
        if IOStreams.respond_to?(:logger=)
          IOStreams.logger = SemanticLogger[IOStreams]
        else
          # Older IOStreams versions
          IOStreams::Pgp.logger = SemanticLogger[IOStreams::Pgp]
        end
      end
    end

    # Redact the application's filter parameters from every log entry. Not before now, since
    # config/initializers/filter_parameter_logging.rb adds to them. Registered before the hook below,
    # so that it runs first.
    config.after_initialize do
      RailsSemanticLogger.redact_filter_parameters(Rails.application.config)
    end

    # Active Record: how slow a query is before it is logged above :debug, and at which level. Read
    # once the application's initializers have run, before the block below swaps the log subscribers
    # and marks the settings as consumed.
    config.after_initialize do
      options = Rails.application.config.rails_semantic_logger
      if options.semantic && defined?(::ActiveRecord)
        subscriber                      = RailsSemanticLogger::ActiveRecord::LogSubscriber
        subscriber.slow_query_duration  = options.slow_query_duration
        # nil, unless the application chose a level, gives the subscriber's own, :warn.
        subscriber.slow_query_log_level = options.slow_query_log_level
      end
    end

    # Active Storage: swap Rails' log subscriber for ours, only when its engine is loaded. Requiring
    # Rails' subscriber loads none of Active Storage's models or services.
    config.after_initialize do
      if Rails.application.config.rails_semantic_logger.semantic && defined?(::ActiveStorage::Engine)
        require "active_storage/log_subscriber"

        RailsSemanticLogger.swap_subscriber(
          ::ActiveStorage::LogSubscriber,
          RailsSemanticLogger::ActiveStorage::LogSubscriber,
          :active_storage
        )
      end
    end

    # Action Dispatch, which logs the redirects declared in the routes. Rails always loads it, as Rails
    # itself depends on it.
    config.after_initialize do
      if Rails.application.config.rails_semantic_logger.semantic
        require "action_dispatch/log_subscriber"

        RailsSemanticLogger.swap_subscriber(
          ::ActionDispatch::LogSubscriber,
          RailsSemanticLogger::ActionDispatch::LogSubscriber,
          :action_dispatch
        )
      end
    end

    # Action Cable has no log subscriber to swap: it logs directly, through its logger. Log its events
    # with this gem's subscriber, and what it logs directly as structured entries, unless the application
    # turned `semantic` off. Attaching the subscriber, and patching Action Cable from its own load hooks,
    # loads none of it.
    config.after_initialize do
      if Rails.application.config.rails_semantic_logger.semantic && defined?(::ActionCable)
        require "rails_semantic_logger/extensions/action_cable/logging"
        RailsSemanticLogger::ActionCable::LogSubscriber.attach_to(:action_cable)
      end
    end

    # The call site of each entry that Rails' own text log subscribers, or those of other gems, log: the
    # application code behind it rather than the subscriber's frame.
    config.after_initialize do
      require "rails_semantic_logger/extensions/active_support/log_subscriber"
    end

    # Once every initializer, config/initializers included, has run.
    config.after_initialize do
      config = Rails.application.config

      # Rails Patches
      require("rails_semantic_logger/extensions/action_cable/tagged_logger_proxy") if defined?(::ActionCable)
      require("rails_semantic_logger/extensions/action_controller/live") if defined?(::ActionController::Live)
      if defined?(::ActionDispatch::DebugExceptions)
        require("rails_semantic_logger/extensions/action_dispatch/debug_exceptions")
      end
      if defined?(::ActionView::StreamingTemplateRenderer::Body)
        require("rails_semantic_logger/extensions/action_view/streaming_template_renderer")
      end
      require("rails_semantic_logger/extensions/active_job/logging") if defined?(::ActiveJob)
      require("rails_semantic_logger/extensions/active_model_serializers/logging") if defined?(::ActiveModelSerializers)

      if config.rails_semantic_logger.semantic
        # Active Job
        if defined?(::ActiveJob)
          require "active_job/log_subscriber"
          RailsSemanticLogger.swap_subscriber(
            ::ActiveJob::LogSubscriber,
            RailsSemanticLogger::ActiveJob::LogSubscriber,
            :active_job
          )
        end

        # Active Record
        if defined?(::ActiveRecord)
          require "active_record/log_subscriber"

          RailsSemanticLogger.swap_subscriber(
            ::ActiveRecord::LogSubscriber,
            RailsSemanticLogger::ActiveRecord::LogSubscriber,
            :active_record
          )
        end

        # Rack
        RailsSemanticLogger::Rack::Logger.started_request_log_level = :info if config.rails_semantic_logger.started

        # Silence asset logging by applying a filter to the Rails logger itself, not any of the appenders.
        if config.rails_semantic_logger.quiet_assets && config.respond_to?(:assets) && config.assets.prefix
          assets_root                                     = config.relative_url_root.to_s + config.assets.prefix
          assets_regex                                    = %r(\A/{0,2}#{assets_root})
          RailsSemanticLogger::Rack::Logger.logger.filter = lambda do |log|
            log.payload[:path] !~ assets_regex if log.payload
          end
        end

        # Action View
        if defined?(::ActionView)
          require "action_view/log_subscriber"

          if config.rails_semantic_logger.rendered
            RailsSemanticLogger::ActionView::LogSubscriber.rendered_log_level = :info
          end
          RailsSemanticLogger.swap_subscriber(
            ::ActionView::LogSubscriber,
            RailsSemanticLogger::ActionView::LogSubscriber,
            :action_view
          )
        end

        # Action Controller
        if defined?(::ActionController)
          require "action_controller/log_subscriber"

          subscriber                       = RailsSemanticLogger::ActionController::LogSubscriber
          subscriber.action_message_format = config.rails_semantic_logger.action_message_format
          subscriber.processing_log_level  = :info if config.rails_semantic_logger.processing
          RailsSemanticLogger.swap_subscriber(
            ::ActionController::LogSubscriber,
            RailsSemanticLogger::ActionController::LogSubscriber,
            :action_controller
          )

          # As each unit of work, such as a request, completes, forget the controllers of its actions, in
          # case one of them never completed.
          Rails.application.executor.to_complete { subscriber.forget_controllers }
        end

        # Action Mailer
        if defined?(::ActionMailer)
          require "action_mailer/log_subscriber"

          RailsSemanticLogger.swap_subscriber(
            ::ActionMailer::LogSubscriber,
            RailsSemanticLogger::ActionMailer::LogSubscriber,
            :action_mailer
          )
        end

        # SolidQueue
        if config.rails_semantic_logger.replace_solid_queue_logger && defined?(::SolidQueue::LogSubscriber)
          RailsSemanticLogger.swap_subscriber(
            ::SolidQueue::LogSubscriber,
            RailsSemanticLogger::SolidQueue::LogSubscriber,
            :solid_queue
          )
        end
      end

      # Forking frameworks (Passenger, Resque, Spring, SolidQueue, etc.) no longer
      # need explicit reopen hooks: Semantic Logger v5 reopens appenders automatically
      # in the child via a Process._fork / Process.daemon hook. Apps that opt out with
      # `SemanticLogger.reopen_on_fork = false` are responsible for reopening themselves.

      console do |_app|
        # Don't use a background thread for logging
        SemanticLogger.sync!
        # Add a stderr logger when running inside a Rails console unless one has already been added.
        RailsSemanticLogger.add_console_appenders

        # Include where each entry was logged, its file, line, and method, on the entries logged in the
        # console, unless the application chose its own call site level. Unlike a backtrace, this reads
        # only the frames up to the code that logged the entry.
        RailsSemanticLogger.record_call_sites_in_console
      end

      # Initialization is complete; the post-init settings have been consumed, so
      # flag changes made after this point (e.g. at runtime) as having no effect.
      config.rails_semantic_logger.fully_initialized!
    end
  end
end
