module RailsSemanticLogger
  # Options for controlling Rails Semantic Logger behavior
  #
  # * Replace Rails' text log subscribers, and the text of the Rack logger, Action Cable and the MongoDB
  #   driver, with structured entries (true, the default). `started`, `processing`, `rendered`,
  #   `quiet_assets`, `action_message_format`, `slow_query_duration` and `slow_query_log_level` apply
  #   only while it is true.
  #
  #     Rack -- Started -- {method: "GET", path: "/users", ip: "127.0.0.1"}
  # rubocop:disable Layout/LineLength
  #     UsersController -- Completed #index -- {controller: "UsersController", action: "index", format: "HTML", method: "GET", path: "/users", status: 200, view_runtime: 3.4, db_runtime: 0.15, queries_count: 1, cached_queries_count: 0, cpu_time: 4.07, idle_time: 0.07, gc_time: 0.0, status_message: "OK"}
  # rubocop:enable Layout/LineLength
  #
  #     config.rails_semantic_logger.semantic = true
  #
  # * Log the Rack "Started" message at :info rather than :debug (false, the default, keeps it out of
  #   production, which logs at :info).
  #
  #     config.rails_semantic_logger.started = true
  #
  # * Log the Action Controller "Processing" message at :info rather than :debug (default false).
  #
  #     config.rails_semantic_logger.processing = true
  #
  # * Log the Action View "Rendering" and "Rendered" messages at :info rather than :debug (default
  #   false).
  #
  #     (46.7ms) ActionView::Base -- Rendered -- {identifier: "data/search/_user.html.haml", gc_time: 0.0}
  #
  #     config.rails_semantic_logger.rendered = true
  #
  # * Log each query that takes at least this many milliseconds at :warn, with where it ran (the file,
  #   line, and method of the application code that ran it), even where :debug, at which Active
  #   Record's queries are logged, is not, as in production. nil, the default, logs no query as slow.
  #
  #     (612.4ms) ActiveRecord::Base -- Sample Load -- {sql: "SELECT ...", binds: {id: 1}}
  #
  #     config.rails_semantic_logger.slow_query_duration = 500 # or 0.5.seconds
  #
  #   Its entry carries the query's SQL, as at :debug. Bind values are filtered by
  #   `config.filter_parameters`, as Active Record filters them, but values written into the SQL
  #   itself, such as `where("email = 'user@example.com'")`, are not: pass values as binds, such as
  #   `where(email: email)`, in code whose queries may be slow.
  #
  #   The level a slow query is logged at, :info, :warn (the default, which nil keeps), :error, or
  #   :fatal:
  #
  #     config.rails_semantic_logger.slow_query_log_level = :info
  #
  # * Where logs go
  #
  #     Unless the application declares its own appenders (see #appenders), Rails Semantic Logger
  #     writes to `log/<environment>.log`, in color unless `config.colorize_logging` is false, and to
  #     the screen under `rails server` where Rails itself logs to stdout (in development unless
  #     daemonized, or with `--log-to-stdout`), Sidekiq in server mode while `replace_sidekiq_logger`
  #     is true, a Delayed Job worker that prints to stdout (`rake jobs:work`) while
  #     `replace_delayed_job_logger` is true, any other server whose `config.ru` calls
  #     RailsSemanticLogger.add_server_appenders (see #appenders), and `rails console`.
  #
  #     Note:
  #       When Semantic Logger fails to log to an appender it logs the error, at :warn and above, to
  #       its internal logger: the default log file, or, when the application declares its own
  #       appenders, the first file declared with `appenders.add(file_name: ...)` that is not
  #       declared with `internal_logger: false`, nor with `append:` false or nil, else STDERR. To
  #       send them elsewhere, give another declared appender `internal_logger: true`, or the file
  #       `internal_logger: false`. Or, from an initializer, send them to stdout:
  #         SemanticLogger.set_internal_logger(io: $stdout)
  #
  # * Do not record any of the metrics of Rails Semantic Logger: the Rails metrics, such as
  #   `http.server.request.duration`, those of Puma's plugin and of the MongoDB driver, and the Sidekiq
  #   and Delayed Job job metrics (`sidekiq.queue.duration`, `delayed_job.queue.duration` and
  #   `messaging.process.duration`).
  #
  #     They are named after the OpenTelemetry semantic conventions where one exists, recorded
  #     whatever is logged, and cost almost nothing until a metric appender is added. Set it in
  #     `config/application.rb` or `config/environments/*.rb`, since the request metrics middleware
  #     is added while the logger is initialized.
  #
  #     config.rails_semantic_logger.metrics = false
  #
  # * Silence the requests for assets (default false; true when `config.assets.quiet` is true)
  #
  #     config.rails_semantic_logger.quiet_assets = true
  #
  # * Change the text of the Action Controller "Processing" and "Completed" messages: a Proc that is
  #   given the `message`, "Processing" or "Completed", and the event's `payload`, and returns the
  #   text.
  #
  #     config.rails_semantic_logger.action_message_format = -> (message, payload) do
  #       "#{message} - #{payload[:controller]}##{payload[:action]}"
  #     end
  #
  # * Do not replace the Sidekiq logger with a Semantic Logger logger. This also leaves out this gem's
  #   Sidekiq job logger and error handler, the Sidekiq job metrics (`sidekiq.queue.duration`,
  #   `messaging.process.duration`), and `sidekiq_queue_depth`, and adds no server appenders when
  #   Sidekiq starts (call RailsSemanticLogger.add_server_appenders from a `Sidekiq.configure_server`
  #   block to add them).
  #
  #     config.rails_semantic_logger.replace_sidekiq_logger = false
  #
  # * Do not replace the Delayed Job logger, nor log its jobs and its worker as structured entries,
  #   nor record its job metrics, nor add the server appenders when a worker that prints to stdout
  #   starts.
  #
  #     config.rails_semantic_logger.replace_delayed_job_logger = false
  #
  # * Do not replace the SolidQueue logger / log subscriber. This also leaves out the Solid Queue
  #   metrics and `solid_queue_queue_depth`.
  #
  #     config.rails_semantic_logger.replace_solid_queue_logger = false
  #
  # * Report how many jobs are ready to run in each of Solid Queue's queues, and how long the oldest of
  #   them has waited: the gauges `solid_queue.queue.depth` and `solid_queue.queue.latency`, by
  #   `messaging.destination.name`.
  #
  #     Off by default, as they read the database each time the metrics are collected, with one query
  #     grouped by queue that reads every job ready to run, which takes longer with a large backlog,
  #     and every 5 minutes the queue names of every job that Solid Queue keeps.
  #     Only Solid Queue's supervisor reads them, and only while a metric appender collects the
  #     metrics, `metrics` is on, and Solid Queue's logger is replaced. Set it in
  #     `config/application.rb` or `config/environments/*.rb`.
  #
  #     config.rails_semantic_logger.solid_queue_queue_depth = true
  #
  # * Report how many jobs wait in each of Sidekiq's queues, and how long the oldest of them has
  #   waited: the gauges `sidekiq.queue.depth` and `sidekiq.queue.latency`, by
  #   `messaging.destination.name`.
  #
  #     Off by default, as they read Redis each time the metrics are collected, with two commands for
  #     each queue. Every Sidekiq server process reads them, as Sidekiq has no supervisor, and only
  #     while a metric appender collects the metrics, `metrics` is on, and Sidekiq's logger is
  #     replaced. Set it in `config/application.rb` or `config/environments/*.rb`.
  #
  #     config.rails_semantic_logger.sidekiq_queue_depth = true
  #
  # * Do not redact the application's filter parameters from every log entry.
  #
  #   Rails filters `config.filter_parameters` only from the request parameters that it logs. By
  #   default, Rails Semantic Logger also has Semantic Logger replace the value of every key that
  #   they match with "[FILTERED]" in every log entry: in its payload, named tags, and context, at
  #   any depth, before any appender writes it. Keys are matched by name, both as written and in
  #   snake_case, so `X-Api-Key` is also matched as `x_api_key`. The filters are read once the
  #   application has initialized, so those added in `config/initializers/*`, such as
  #   `config/initializers/filter_parameter_logging.rb`, apply. See `SemanticLogger.sensitive_keys=`.
  #
  #   Note:
  #   * The filters match any key that contains them, so Rails' default filters (:passw, :email,
  #     :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc) also redact
  #     keys such as `max_tokens`, `token_count`, `cache_key`, and `api_key_id`, every `email`, and
  #     the `concurrency_key` of Solid Queue's entries.
  #   * Rails' default filters do not match `Authorization` or `Cookie`; add them to
  #     `config.filter_parameters` to redact those, e.g. `config.filter_parameters += [:authorization]`.
  #   * Active Job `arguments` are logged as JSON text, which is not redacted. For a job that
  #     takes a secret, leave its arguments out of the log with `self.log_arguments = false`.
  #   * Proc filters are not applied, since they change values rather than match keys.
  #   * A dotted filter, such as "credit_card.code", only matches a key named that, not a `code` key
  #     nested in `credit_card`, including the "model.attribute" filters that Rails adds for Active
  #     Record encrypted attributes.
  #   * An application that assigns its own `SemanticLogger.sensitive_keys` keeps them. Assigning
  #     nil does not turn redaction off, since it cannot be told apart from never assigning it: use
  #     this option.
  #   * Entries logged before the application has initialized may not be redacted.
  #
  #     config.rails_semantic_logger.redact_filter_parameters = false
  class Options
    # Settings that take effect in this gem's `:initialize_logger` initializer, before
    # `config/initializers/*` is loaded, and that the engine's hooks read again later in the boot, some
    # of them after `config/initializers/*`. So that every hook acts on the value that took effect, each
    # keeps the value it had when the logger was initialized: a change after that, such as from
    # `config/initializers/*`, warns and is ignored.
    LOGGER_INIT_SETTINGS = %i[
      semantic metrics replace_sidekiq_logger replace_solid_queue_logger replace_delayed_job_logger
      solid_queue_queue_depth sidekiq_queue_depth
    ].freeze

    # Settings that take effect as Rails finishes initializing (`config.after_initialize`), after
    # `config/initializers/*`, which may still set them. Each keeps the value it had then: a change
    # after the application has booted warns and is ignored.
    POST_INIT_SETTINGS = %i[
      started processing rendered quiet_assets action_message_format redact_filter_parameters
      slow_query_duration slow_query_log_level
    ].freeze

    attr_reader(*LOGGER_INIT_SETTINGS, *POST_INIT_SETTINGS)

    LOGGER_INIT_SETTINGS.each do |setting|
      define_method("#{setting}=") do |value|
        if logger_initialized?
          RailsSemanticLogger.warn_initialized_too_late(setting)
        else
          instance_variable_set(:"@#{setting}", value)
        end
      end
    end

    POST_INIT_SETTINGS.each do |setting|
      define_method("#{setting}=") do |value|
        if fully_initialized?
          RailsSemanticLogger.warn_initialized_too_late(setting, config_initializers_too_late: false)
        else
          instance_variable_set(:"@#{setting}", value)
        end
      end
    end

    # The appender options that `config.rails_semantic_logger.appenders` replaces, deprecated in v5 and
    # removed in v6. `bin/rails generate rails_semantic_logger:install` converts them into appenders.
    DEPRECATED_APPENDER_OPTIONS = %i[format ap_options filter add_file_appender console_logger].freeze

    # Setting one raises NoMethodError, naming the generator, except while that generator runs:
    # `rails generate` loads config/application.rb, so raising there would keep it from rewriting it.
    DEPRECATED_APPENDER_OPTIONS.each do |option|
      define_method(:"#{option}=") do |_value|
        next if self.class.generating?

        raise NoMethodError,
              "config.rails_semantic_logger.#{option} was removed in Rails Semantic Logger v6. Run " \
              "`bin/rails generate rails_semantic_logger:install`, which replaces it with the appenders it " \
              "stood for, in config.rails_semantic_logger.appenders."
      end
    end

    # Whether `rails generate` (or `rails destroy`) is running, which loads the application's
    # configuration to run a generator, such as rails_semantic_logger:install.
    def self.generating?
      defined?(::Rails::Command::GenerateCommand) || defined?(::Rails::Command::DestroyCommand) ? true : false
    end

    # Setup default values
    def initialize
      @semantic                   = true
      @metrics                    = true
      @started                    = false
      @processing                 = false
      @rendered                   = false
      @quiet_assets               = false
      @action_message_format      = nil
      @replace_sidekiq_logger     = true
      @replace_solid_queue_logger = true
      @replace_delayed_job_logger = true
      @solid_queue_queue_depth    = false
      @sidekiq_queue_depth        = false
      @redact_filter_parameters   = true
      @slow_query_duration        = nil
      @slow_query_log_level       = nil
      @logger_initialized         = false
      @fully_initialized          = false
    end

    # Declare the appenders for Rails Semantic Logger to create, replacing the
    # default file appender:
    #
    #   config.rails_semantic_logger.appenders do |appenders|
    #     appenders.add(file_name: "log/#{Rails.env}.log", formatter: :json)
    #     appenders.add_server(io: $stdout, formatter: :color)
    #     appenders.add_console(io: $stderr, formatter: :color)
    #   end
    #
    # The method names the context in which the appender is created; the destination
    # is an ordinary `SemanticLogger.add_appender` argument. Use `add` for an
    # appender that is always created, `add_server` for one created only when serving
    # (defaults to `$stdout`), and `add_console` for one created only inside a
    # `rails console` session (defaults to `$stderr`). Any appender works in any context,
    # so a context may declare several (e.g. a server-only stdout and file appender).
    #
    # `add_server` appenders are created automatically by `rails server` only when Rails
    # itself would log to stdout (in development unless daemonized, or with
    # `--log-to-stdout`), by Sidekiq in server mode, and by a Delayed Job worker that is
    # not quiet. App servers without a first-party hook (bare puma, rackup, Passenger,
    # Unicorn) are not detected; create them from `config.ru` instead, once the application is
    # loaded, which works with every Rack server in every mode (see
    # RailsSemanticLogger.add_server_appenders):
    #
    #   require_relative "config/environment"
    #   RailsSemanticLogger.add_server_appenders
    #
    #   run Rails.application
    #   Rails.application.load_server
    #
    # `rails server` loads `config.ru` too, so that call then creates them under `rails server` in
    # every environment.
    #
    # Returns the underlying RailsSemanticLogger::Appenders collection. When at
    # least one appender has been declared, the default file appender and the default
    # screen appenders of `rails server` and `rails console` are no longer created.
    #
    # Once the logger is initialized, which creates the `add` appenders, the block is not called: a
    # declaration from `config/initializers/*` warns and is ignored, so that the appenders created are
    # always those declared in time.
    def appenders
      @appenders ||= RailsSemanticLogger::Appenders.new
      if block_given?
        if logger_initialized?
          RailsSemanticLogger.warn_initialized_too_late(:appenders)
        else
          yield @appenders
        end
      end
      @appenders
    end

    # Whether the application declared its own appenders via #appenders.
    def appenders?
      defined?(@appenders) && @appenders.any?
    end

    # Marks that Rails Semantic Logger has built its logger and the `add` appenders. Called by the
    # engine at the end of the `:initialize_logger` initializer. From now on, the LOGGER_INIT_SETTINGS
    # and the appenders keep their values: a change warns and is ignored. This is the classic mistake of
    # configuring the logger in `config/initializers/*`, which Rails loads *after* the logger is
    # initialized.
    def logger_initialized!
      @logger_initialized = true
    end

    # Marks that Rails has finished initializing the application (the engine's
    # `config.after_initialize` has run). Called by the engine. From now on, the POST_INIT_SETTINGS keep
    # their values too: a change warns and is ignored. The warning does not tell the application to avoid
    # `config/initializers/*`, where these still take effect.
    def fully_initialized!
      @fully_initialized = true
    end

    private

    def logger_initialized?
      @logger_initialized
    end

    def fully_initialized?
      @fully_initialized
    end
  end
end
