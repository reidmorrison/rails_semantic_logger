module RailsSemanticLogger
  # Collects the appenders declared by the application via:
  #
  #   config.rails_semantic_logger.appenders do |appenders|
  #     appenders.add(file_name: "log/#{Rails.env}.log", formatter: :json)
  #     appenders.add_server(io: $stdout, formatter: :color)
  #     appenders.add_console(io: $stderr, formatter: :color)
  #   end
  #
  # When at least one appender is declared this way, Rails Semantic Logger stops
  # building its own default file appender and default screen appenders, and creates
  # the appenders declared here instead (beside any that the application adds itself,
  # such as with `config.semantic_logger.add_appender`).
  #
  # The methods name the *context* in which the appender is created; the
  # destination and formatting are ordinary `SemanticLogger.add_appender` arguments:
  #
  #   #add         - always created, during Rails initialization.
  #   #add_server  - created only when serving: by `rails server` when Rails itself
  #                  would log to stdout (in development unless daemonized, or with
  #                  `--log-to-stdout`), by Sidekiq in server mode, by a Delayed Job
  #                  worker that is not quiet, or by the application's own call to
  #                  RailsSemanticLogger.add_server_appenders, such as from `config.ru`.
  #                  Defaults to `$stdout`.
  #   #add_console - created only inside a `rails console` session. Defaults to
  #                  `$stderr` so log output does not tangle with command results.
  #
  # Because each call appends to its context, any appender works in any context,
  # and a context can have several (e.g. a server-only stdout *and* file appender).
  #
  # A metric appender named by a Symbol, such as `metric: :otlp`, also sends Semantic Logger's own
  # metrics (`internal_metrics: true`) unless it says `internal_metrics: false`: next to the metrics of
  # Rails, the few series of the logging pipeline (entries processed, dropped, and queued) cost little,
  # and show whether logging keeps up. Semantic Logger's own default stays off, for an application that
  # adds its metric appender with SemanticLogger.add_appender. A metric appender given as an instance
  # was created with its own options, so it is left as it is.
  class Appenders
    include Enumerable

    # Destination keys understood by SemanticLogger.add_appender. When none is
    # supplied to #add_server / #add_console, the context's default stream is used.
    DESTINATIONS = %i[io file_name appender logger metric].freeze

    # The destinations that take the default formatter: a stream or a file.
    FORMATTED_DESTINATIONS = %i[io file_name].freeze

    # Whether a metric appender declared here with this `metric:`, and without `internal_metrics:`,
    # sends Semantic Logger's own metrics: one named by a Symbol, such as :otlp, does. One given as an
    # instance was created with its own options.
    def self.internal_metrics_by_default?(metric)
      metric.is_a?(Symbol)
    end

    def initialize
      @definitions = []
      @server      = []
      @console     = []
    end

    # Declare an appender. Accepts the same arguments (and optional block) as
    # SemanticLogger.add_appender. Returns self so calls can be chained.
    def add(**args, &block)
      @definitions << [metric_defaults(args), block]
      self
    end

    # Declare an appender that is only created when the application is serving:
    # by `rails server` when Rails itself would log to stdout (in development unless
    # daemonized, or with `--log-to-stdout`), by Sidekiq in server mode, by a Delayed
    # Job worker that is not quiet, or when the app calls
    # RailsSemanticLogger.add_server_appenders, such as from `config.ru` for another server.
    # It is never created during a non-serving boot (rake tasks, runners,
    # generators), so it only appears where it is useful.
    #
    # Accepts the same arguments (and optional block) as SemanticLogger.add_appender.
    # When no destination is given it defaults to `$stdout`; the formatter of a
    # stream or a file defaults to `:color`.
    def add_server(**args, &block)
      @server << [defaults(args, io: $stdout), block]
      self
    end

    # Declare an appender that is only created when running inside a `rails console`
    # session. Identical to #add_server except it defaults to `$stderr`.
    #
    # Accepts the same arguments (and optional block) as SemanticLogger.add_appender.
    def add_console(**args, &block)
      @console << [defaults(args, io: $stderr), block]
      self
    end

    # The appenders declared via #add_server / #add_console, each as
    # [Hash args, Proc|nil block].
    attr_reader :server, :console

    # Yields each #add declaration as [Hash args, Proc|nil block].
    def each(&)
      @definitions.each(&)
    end

    def any?
      @definitions.any? || @server.any? || @console.any?
    end

    # Whether an appender declared with #add turns the option on, such as :internal_logger: set to
    # anything but nil or false.
    def declares?(option)
      @definitions.any? { |args, _block| args[option] }
    end

    private

    # Turns on Semantic Logger's own metrics for a metric appender named by a Symbol that does not say.
    def metric_defaults(args)
      return args unless self.class.internal_metrics_by_default?(args[:metric]) && !args.key?(:internal_metrics)

      args.merge(internal_metrics: true)
    end

    # Apply the context default stream and formatter, without overriding a
    # destination (io/file_name/...) the caller already supplied. Colored text is
    # meant for a screen or a file that a person reads, so only a stream or a file
    # gets the default formatter; any other destination keeps its own. (A metric
    # appender also refuses one, with an ArgumentError.)
    def defaults(args, io:)
      args      = metric_defaults(args).dup
      args[:io] = io unless DESTINATIONS.any? { |key| args.key?(key) }
      args[:formatter] = :color if !args.key?(:formatter) && FORMATTED_DESTINATIONS.any? { |key| args.key?(key) }
      args
    end
  end
end
