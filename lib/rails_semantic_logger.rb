require "semantic_logger"
require "rails_semantic_logger/extensions/rails/server" if defined?(Rails::Server)
require "rails_semantic_logger/engine"

module RailsSemanticLogger
  module ActionCable
    autoload :LogSubscriber, "rails_semantic_logger/action_cable/log_subscriber"
    autoload :LoggedData, "rails_semantic_logger/action_cable/logged_data"
  end

  module ActionController
    autoload :LogSubscriber, "rails_semantic_logger/action_controller/log_subscriber"
  end

  module ActionDispatch
    autoload :LogSubscriber, "rails_semantic_logger/action_dispatch/log_subscriber"
  end

  module ActionMailer
    autoload :LogSubscriber, "rails_semantic_logger/action_mailer/log_subscriber"
  end

  module ActionView
    autoload :LogSubscriber, "rails_semantic_logger/action_view/log_subscriber"
  end

  module ActiveJob
    autoload :LogSubscriber, "rails_semantic_logger/active_job/log_subscriber"
  end

  module ActiveRecord
    autoload :LogSubscriber, "rails_semantic_logger/active_record/log_subscriber"
  end

  module ActiveStorage
    autoload :LogSubscriber, "rails_semantic_logger/active_storage/log_subscriber"
  end

  module Mongo
    autoload :CommandLog, "rails_semantic_logger/mongo/command_log"
  end

  module DelayedJob
    autoload :JobLogger, "rails_semantic_logger/delayed_job/job_logger"
    autoload :Plugin, "rails_semantic_logger/delayed_job/plugin"
    autoload :Worker, "rails_semantic_logger/delayed_job/worker"
  end

  module Rack
    autoload :Logger, "rails_semantic_logger/rack/logger"
    autoload :Metrics, "rails_semantic_logger/rack/metrics"
    autoload :RequestQueue, "rails_semantic_logger/rack/request_queue"
  end

  module Sidekiq
    autoload :Defaults, "rails_semantic_logger/sidekiq/defaults"
    autoload :JobLogger, "rails_semantic_logger/sidekiq/job_logger"
    autoload :Loggable, "rails_semantic_logger/sidekiq/loggable"
  end

  module SolidQueue
    autoload :LogSubscriber, "rails_semantic_logger/solid_queue/log_subscriber"
  end

  autoload :ApplicationFrame, "rails_semantic_logger/application_frame"
  autoload :BacktraceCleaner, "rails_semantic_logger/backtrace_cleaner"
  autoload :LoggedArguments, "rails_semantic_logger/logged_arguments"
  autoload :SilencedBelowLevel, "rails_semantic_logger/silenced_below_level"
  autoload :Stopwatch, "rails_semantic_logger/stopwatch"
  autoload :Metrics, "rails_semantic_logger/metrics"
  autoload :Appenders, "rails_semantic_logger/appenders"
  autoload :Options, "rails_semantic_logger/options"

  # Deprecator for this gem's deprecations, registered with the application as
  # Rails.application.deprecators[:rails_semantic_logger].
  def self.deprecator
    @deprecator ||= ActiveSupport::Deprecation.new("7.0", "rails_semantic_logger")
  end

  # Whether an entry that the logger logs at the level records a call site: the logger logs at that
  # level, and the level is at or above SemanticLogger.call_site_level. Otherwise there is no reason
  # to look for the entry's call site. The level is any that Semantic Logger accepts, such as :info
  # or ::Logger::INFO.
  def self.call_site?(logger, level)
    SemanticLogger.call_site?(level) && logger.public_send(:"#{SemanticLogger.normalize_level(level)}?")
  end

  # Returns the call site of an entry about the exception that the logger logs at the level, or nil
  # when the entry records none: where the application raised the exception (see
  # ApplicationFrame.in_backtrace), or else false, as for a routing error raised in middleware, or an
  # exception that Rails raised itself, so that the entry records no call site rather than the frame
  # that logged it.
  def self.exception_call_site(exception, backtrace_cleaner, logger, level)
    return unless call_site?(logger, level)

    ApplicationFrame.in_backtrace(exception, backtrace_cleaner).call_site || false
  end

  # Returns [SemanticLogger::CallSite|nil] where the class's instance method is defined, such as a
  # controller's action or a job's #perform, labelled with the class or module that defines it, as
  # Ruby 3.4 labels the method's frames, such as "ArticlesController#index". It is the call site of an
  # entry about that method when none of the application's code is on the stack, as when Rails
  # reports that an action has completed.
  #
  # nil when the class has no such method, as for an action that only renders its template, or when
  # Ruby cannot say where it is defined.
  def self.method_call_site(klass, method_name)
    method     = klass.instance_method(method_name)
    path, line = method.source_location
    return unless path.is_a?(String) && line.is_a?(Integer)

    owner = method.owner.name
    label = owner ? "#{owner}##{method_name}" : method_name.to_s
    SemanticLogger::CallSite.new(path: -path, line: line, label: -label)
  rescue NameError
    nil
  end

  # Record where each entry was logged in development, at every level, rather than only at the call
  # site level that Semantic Logger starts with. The engine calls this before the application's
  # configuration is read, so that config/application.rb, config/environments/development.rb or an
  # initializer can choose another level, or turn it off with
  # `config.semantic_logger.call_site_level = nil`. It replaces a level set before then, such as by a
  # gem or above the application's class in config/application.rb. Other environments keep Semantic
  # Logger's level. Rails' verbose_query_logs, verbose_enqueue_logs and verbose_redirect_logs record
  # the call sites of their entries whatever the level, even nil.
  def self.record_call_sites_in_development(env)
    SemanticLogger.call_site_level = :trace if env.development?
    @starting_call_site_level      = SemanticLogger.call_site_level
  end

  # Inside `rails console`, record where each entry was logged, its file, line, and method, at the
  # default level and above, unless the application chose its own call site level, such as nil, or
  # one that already records them. The engine calls this from its console hook. A level that the
  # application set to the one it started with cannot be told apart from none, so it is lowered too.
  def self.record_call_sites_in_console
    return unless SemanticLogger.call_site_level == @starting_call_site_level
    return if SemanticLogger.call_site?(SemanticLogger.default_level)

    SemanticLogger.call_site_level = SemanticLogger.default_level
  end

  # Redact the application's filter parameters (`config.filter_parameters`) from every log entry,
  # by making them Semantic Logger's sensitive keys (see SemanticLogger.sensitive_keys=), unless
  # the application turned this off with `config.rails_semantic_logger.redact_filter_parameters`,
  # or assigned its own `SemanticLogger.sensitive_keys`. An assigned nil cannot be told apart from
  # none, so it does not turn redaction off.
  #
  # Called by the engine once the application has initialized, so that the filters added in
  # `config/initializers/*` apply.
  #
  # Proc filters are left out: Semantic Logger asks the filter about each key by name alone, with
  # no value, and a Proc filter changes the value it is given, rather than saying whether the key
  # is sensitive.
  def self.redact_filter_parameters(config)
    return unless config.rails_semantic_logger.redact_filter_parameters
    return unless SemanticLogger.sensitive_keys.nil?

    filters = config.filter_parameters.reject { |filter| filter.respond_to?(:call) }
    return if filters.empty?

    SemanticLogger.sensitive_keys = ActiveSupport::ParameterFilter.new(filters)
  end

  # Warn that a setting was changed too late to take effect, so the change is ignored: the setting keeps
  # the value that took effect (see RailsSemanticLogger::Options). When `config_initializers_too_late`
  # is true (the default), the setting took effect while the logger was built, *before*
  # `config/initializers/*` is loaded, so that location is called out as too late. When false, the
  # setting took effect at the end of initialization (`config/initializers/*` still works) and only a
  # change after the application has booted is too late.
  def self.warn_initialized_too_late(setting, config_initializers_too_late: true)
    env       = defined?(Rails) && Rails.respond_to?(:env) ? Rails.env : "<env>"
    locations = "`config/application.rb` or `config/environments/#{env}.rb`"
    locations += " (or a `config/initializers/*` file)" unless config_initializers_too_late
    suffix    = config_initializers_too_late ? "; `config/initializers/*` is loaded too late." : "."
    warn(
      "[rails_semantic_logger] `config.rails_semantic_logger.#{setting}` was set too late to take " \
      "effect, so it is ignored. Set it in #{locations}#{suffix}"
    )
  end

  # Create the appenders declared via `config.rails_semantic_logger.appenders` with
  # `add_server` (or the default stdout appender when the application declared no
  # appenders of its own).
  #
  # Called automatically for the server contexts that have a first-party hook: `rails server`
  # when Rails itself would log to stdout (in development unless daemonized, or with
  # `--log-to-stdout`), Sidekiq in server mode, and a Delayed Job worker that is not quiet.
  # App servers without such a hook (bare puma, rackup, Passenger, Unicorn) cannot be detected
  # reliably, so call this from `config.ru` instead of relying on a guess, once the application is
  # loaded:
  #
  #   require_relative "config/environment"
  #   RailsSemanticLogger.add_server_appenders
  #
  #   run Rails.application
  #   Rails.application.load_server
  #
  # Every Rack server loads `config.ru` before it serves requests, in every mode, a Puma cluster
  # included: its workers inherit the appenders from a master that preloads the application, or else
  # load `config.ru` themselves. Not from Puma's `after_booted` hook (`on_booted` before Puma 7), which
  # runs only in a cluster's master, once its workers have booted. `rails server` loads `config.ru` too,
  # so that call then creates the `add_server` appenders under `rails server` in every environment;
  # where `rails server` also calls this method itself (see above), its own call then adds nothing.
  #
  # Once a call has added them, it adds nothing while any of the appenders it added is still among
  # Semantic Logger's appenders, so that a process that is a server in more than one way, such as
  # `rails server` that also starts a Delayed Job worker, or `rails server` with that call in
  # `config.ru`, does not write each entry twice. A process forked from one that added them inherits
  # them, and adds none. Once every one it added has been removed, such as by
  # `SemanticLogger.clear_appenders!`, it adds them again; one removed while another stays is not
  # added back. After a call that finished having added none, such as when the application declared
  # no `add_server` appenders, or Semantic Logger ignored a second stdout appender, it adds nothing
  # again. A call that raised before it added any is not remembered: the next call tries again, and
  # raises again.
  def self.add_server_appenders
    @server_appenders_mutex.synchronize do
      return if @server_appenders && server_appenders_present?

      added    = []
      finished = false
      begin
        options = Rails.application.config.rails_semantic_logger
        # The default screen appender, when the application declared no appenders of its own.
        if !options.appenders? && !SemanticLogger.appenders.console_output?
          keep_server_appender(added, SemanticLogger.add_appender(io: $stdout, formatter: :color))
        end

        options.appenders.server.each do |args, block|
          keep_server_appender(added, SemanticLogger.add_appender(**args, &block))
        end
        finished = true
      ensure
        # A call that raised partway is remembered only when it added an appender, so that a later
        # call adds none of them again, but tries again, and raises again, after one that added none.
        @server_appenders = added if finished || added.any?
      end
    end
  end
  @server_appenders_mutex = Mutex.new

  # Whether the appenders that add_server_appenders added are still there: any of them, or, when it
  # added none, always.
  def self.server_appenders_present?
    @server_appenders.empty? || @server_appenders.any? { |appender| SemanticLogger.appenders.include?(appender) }
  end
  private_class_method :server_appenders_present?

  # Semantic Logger returns no appender for one that it ignored, such as a second stdout appender.
  def self.keep_server_appender(added, appender)
    added << appender if appender
  end
  private_class_method :keep_server_appender

  # Forgets what add_server_appenders added, or puts back what it returned, and returns what it
  # remembered: for tests, which add and remove the appenders around each test.
  def self.reset_server_appenders(remembered = nil)
    @server_appenders_mutex.synchronize do
      previous          = @server_appenders
      @server_appenders = remembered
      previous
    end
  end
  private_class_method :reset_server_appenders

  # Console (REPL) counterpart of .add_server_appenders, used by the `rails console`
  # hook. When the application declared its own appenders, its `add_console`
  # declarations apply; otherwise the default stderr console appender is added.
  def self.add_console_appenders
    options = Rails.application.config.rails_semantic_logger
    # The default console appender, when the application declared no appenders of its own.
    if !options.appenders? && !SemanticLogger.appenders.console_output?
      SemanticLogger.add_appender(io: $stderr, formatter: :color)
    end

    options.appenders.console.each { |args, block| SemanticLogger.add_appender(**args, &block) }
  end

  # Returns [Hash|Symbol] the formatter of the default log file, log/<environment>.log: in color,
  # with single-line Amazing Print, or plain text when the application turned colorized logging off. The
  # rails_semantic_logger:install generator writes it into the appenders it lists.
  def self.default_file_formatter(colorize: true)
    colorize ? {color: {ap: {multiline: false}}} : :default
  end

  # Returns [String] the application's log file, `config.paths["log"].first`, as a file name for
  # Semantic Logger, which reads a `%` in a file name as a format directive, such as `%p`: with each
  # `%` of `config.root` doubled, since that is where the application lives, not a pattern, as under a
  # directory named `my%20app`. A directive in what the application set, such as
  # `config.paths["log"] = "log/app-%p.log"`, is left for Semantic Logger to expand. A relative path is
  # expanded against the root, as Rails expands it, also when it leaves the root, as
  # `../../shared/log/production.log` does in a release directory; an absolute one gets the escape
  # where it starts with the root, as `Rails.root.join("log/app.log")` does. The default log file uses
  # it, and so does the appenders block that the rails_semantic_logger:install generator writes.
  def self.default_log_file_name(config)
    root = config.root.to_s
    path = config.paths["log"].to_ary.first.to_s
    return File.expand_path(path, root.gsub("%", "%%")) unless File.absolute_path?(path)
    return path unless path.start_with?("#{root}/")

    root.gsub("%", "%%") + path.delete_prefix(root)
  end

  # Returns [SemanticLogger::Logger] the Rails logger, once the appenders that the application
  # declared, or else the default log file, log/<environment>.log, and the internal logger are set.
  # A log file that cannot be opened or written, an IOError or SystemCallError, leaves the logs on
  # $stderr at :warn, so that the application still starts. Any other error stops the boot, such as
  # the ArgumentError or TypeError of an option that Semantic Logger refuses, of a declared appender
  # or of the internal logger: a configuration error is fatal.
  def self.create_logger(config)
    if config.rails_semantic_logger.appenders?
      # The application declared its own appenders; create those and skip the default file appender.
      RailsSemanticLogger.add_appenders(config.rails_semantic_logger.appenders)
    else
      # The default file appender, log/<environment>.log, in color unless the application turned
      # colorized logging off.
      path = config.paths["log"].first

      formatter = RailsSemanticLogger.default_file_formatter(colorize: config.colorize_logging != false)

      file_name = default_log_file_name(config)

      # Semantic Logger reports its own problems, such as an appender that fails to write, to the log
      # file too, at :warn and above.
      SemanticLogger.add_appender(file_name: file_name, formatter: formatter, internal_logger: true)
    end

    SemanticLogger[Rails]
  rescue IOError, SystemCallError => e
    # If unable to create the appenders, log to standard error with warning level only
    SemanticLogger.default_level = :warn

    SemanticLogger.set_internal_logger(io: $stderr)
    SemanticLogger.add_appender(io: $stderr)

    message =
      if path
        "Rails Error: Unable to access log file. Please ensure that #{path} exists and is writable " \
          "(i.e. make it writable for user and group: chmod 0664 #{path})."
      else
        "Rails Error: Unable to create the configured appenders."
      end
    logger = SemanticLogger[Rails]
    logger.warn(
      "#{message} The log level has been raised to WARN and the output directed to STDERR " \
      "until the problem is fixed.",
      e
    )
    logger
  end

  # Create each appender declared via `config.rails_semantic_logger.appenders`.
  # Semantic Logger reports its own problems, such as failures writing to the other appenders, to the
  # file of the first appender declared with `add(file_name: ...)` (if any; not `add_server` or
  # `add_console`), at :warn and above, so that they are still recorded somewhere durable: it is added
  # with `internal_logger:`, from which Semantic Logger builds the internal logger with the file's own
  # options, such as `reopen_period:` and `permissions:`, and a formatter of its own. A file appender
  # declared as an instance, with `appender:`, does not count, nor does a file declared with
  # `internal_logger: false`, which leaves the next one to be claimed (nil is the same as none), nor
  # one declared with `append: false`, which would write over the internal logger's reports. When
  # the application gave an appender declared with `add` its own `internal_logger:`, that one is the
  # internal logger's and none is claimed.
  def self.add_appenders(appenders)
    claimed = appenders.declares?(:internal_logger)
    appenders.each do |args, block|
      if !claimed && args[:file_name] && args[:internal_logger].nil? && appended?(args)
        args    = args.merge(internal_logger: internal_logger_claim(args[:formatter], block))
        claimed = true
      end
      SemanticLogger.add_appender(**args, &block)
    end
  end

  # Returns the `internal_logger:` of the declared log file: `true`, so that the internal logger's
  # formatter is built from the file's own, a Symbol or Hash. Semantic Logger cannot build one from a
  # formatter object, Proc, Method or block, which must not be shared between two writers, so the
  # internal logger then writes in the default format.
  def self.internal_logger_claim(formatter, block)
    return {formatter: :default} if block || !(formatter.nil? || formatter.is_a?(Symbol) || formatter.is_a?(Hash))

    true
  end
  private_class_method :internal_logger_claim

  # Whether the declared file is appended to, as it is unless the declaration sets `append:` to false
  # or nil.
  def self.appended?(args)
    !args.key?(:append) || args[:append]
  end
  private_class_method :appended?

  # Gives the framework that loads as `load_hook`, such as :active_job, the logger, as it loads,
  # unless the application configured one of its own: only while it has Rails' logger.
  def self.give_logger(load_hook, logger)
    ActiveSupport.on_load(load_hook) { self.logger = logger if self.logger.equal?(::Rails.logger) }
  end

  # Detaches Rails' log subscribers of old_class from ActiveSupport::Notifications, and on Rails 8.2
  # from ActiveSupport.event_reporter, then attaches new_class to the namespace, such as
  # :active_record.
  def self.swap_subscriber(old_class, new_class, namespace)
    subscribers = ActiveSupport::LogSubscriber.subscribers.grep(old_class)
    subscribers.each { |subscriber| unattach(subscriber) }
    unsubscribe_event_reporter(old_class)

    new_class.attach_to(namespace)
  end

  # Rails 8.2 moved its text log subscribers onto ActiveSupport.event_reporter,
  # so they are no longer attached to ActiveSupport::Notifications.
  def self.unsubscribe_event_reporter(old_class)
    return unless defined?(ActiveSupport::EventReporter::LogSubscriber)
    return unless old_class < ActiveSupport::EventReporter::LogSubscriber

    ActiveSupport.event_reporter.unsubscribe(old_class)
  end

  def self.unattach(subscriber)
    subscriber_patterns(subscriber).each do |pattern|
      listeners_for(ActiveSupport::Notifications.notifier, pattern).each do |sub|
        next unless sub.instance_variable_get(:@delegate) == subscriber

        ActiveSupport::Notifications.unsubscribe(sub)
      end
    end

    ActiveSupport::LogSubscriber.subscribers.delete(subscriber)
  end

  def self.subscriber_patterns(subscriber)
    subscriber.patterns.keys
  end

  def self.listeners_for(notifier, pattern)
    notifier.all_listeners_for(pattern)
  end

  private_class_method :listeners_for, :subscriber_patterns, :unattach, :unsubscribe_event_reporter
end

require("rails_semantic_logger/extensions/active_support/logger") if defined?(ActiveSupport::Logger)
require("rails_semantic_logger/extensions/action_view/structured_event_start")
require("rails_semantic_logger/extensions/solid_queue/flush_on_shutdown")
