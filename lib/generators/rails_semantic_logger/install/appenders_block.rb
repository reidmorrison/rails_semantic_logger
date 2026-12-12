require "erb"
require_relative "logger_settings"

module RailsSemanticLogger
  module Generators
    # The explicit `config.rails_semantic_logger.appenders` block of one environment, as Ruby source.
    #
    # Its active lines create exactly the appenders that Rails Semantic Logger creates when an
    # application declares none: the log file, config.paths["log"], with the formatter that
    # RailsSemanticLogger.default_file_formatter gives, the screen under `rails server`, Sidekiq, a
    # Delayed Job worker, or a server whose config.ru calls RailsSemanticLogger.add_server_appenders,
    # and the screen under `rails console`. Listing them lets the application see, and change, where
    # its logs go. A deployed environment also lists, commented out, the usual alternatives.
    #
    # Except where the environment's `config.logger` wrote to standard output, as Rails 7.1 and later
    # write in production, for a platform such as Kamal or Docker to read: standard output then takes
    # the place of the log file, and of the screen lines, which would print each entry twice.
    #
    # It carries the deprecated appender options that the application set, as the engine applies them:
    # `format` and `ap_options` become the log file's formatter, `filter` its filter,
    # `add_file_appender = false` comments out the log file, and `console_logger = false` the screen.
    # It lists each appender that the application added with `config.semantic_logger.add_appender`,
    # and, as Rails Semantic Logger did, comments out the screen lines when one of those already
    # writes to the screen.
    class AppendersBlock
      TEMPLATE = File.expand_path("templates/appenders.rb.erb", __dir__)

      # The lines of development's block that point to the observability generator (see the template),
      # with the blank line above them.
      OBSERVABILITY_HINT = %r{
        ^[ \t]*\r?\n
        [ \t]*\#\ To\ also\ send\ the\ logs\ and\ metrics\ to\ a\ local\ OpenTelemetry\ Collector.*\r?\n
        [ \t]*\#\ \ \ bin/rails\ generate\ rails_semantic_logger:observability[ \t]*\r?\n
      }x

      # Returns [String] the text of an environment's file without the lines of its block that point to
      # the observability generator, for that generator once it has run.
      def self.without_observability_hint(text)
        text.sub(OBSERVABILITY_HINT, "")
      end

      # environment: [String] such as "production", from the name of the environment's file.
      # options:     [Hash] the value of each deprecated appender option, by name, as Ruby source (see LoggerSettings).
      # appenders:   [Array<String>] the arguments of each appender the application added itself.
      # colorize:    [true|false] whether colorized logging is on, as `config.colorize_logging` says.
      # stdout:      [true|false] whether the environment's `config.logger`, which Rails Semantic Logger
      #              replaces, wrote to standard output.
      # screen:      [true|false] whether an appender that stays outside the block, such as one that
      #              config/application.rb adds, already writes to the screen.
      # observability: [true|false] whether development's block points to the observability generator,
      #              which it does not when that generator is the one that runs.
      def initialize(environment:, options: {}, appenders: [], colorize: true, stdout: false, screen: false,
                     observability: true)
        @environment   = environment
        @options       = options
        @appenders     = appenders
        @colorize      = colorize
        @stdout        = stdout
        @screen        = screen
        @observability = observability
      end

      # Returns [String] the block, indented for the `Rails.application.configure` block of the
      # environment's file, followed by a blank line.
      def to_s
        ERB.new(File.read(TEMPLATE), trim_mode: "-").result(binding)
      end

      # Whether every line of the block would be commented out. A block that declares no appender
      # declares nothing, so the engine would create its default appenders instead.
      def empty?
        !file? && !stdout? && !screen? && @appenders.empty?
      end

      private

      attr_reader :environment

      def development? = environment == "development"

      def observability_hint? = development? && @observability

      def test? = environment == "test"

      # Any environment other than development and test is deployed, such as production or staging.
      def deployed? = !development? && !test?

      def file? = @options[:add_file_appender] != "false" && !stdout?

      # Whether it always logs to standard output, as the environment's `config.logger` did, unless
      # another appender already writes to the screen.
      def stdout? = @stdout && !screen_appender?

      def screen?
        return false if stdout? || @options[:console_logger] == "false"

        !screen_appender?
      end

      # Whether an appender that the application added writes to the screen, outside the block or in it.
      def screen_appender?
        @screen || @appenders.any? { |args| LoggerSettings.screen_appender?(args) }
      end

      # The standard output that takes the place of the log file, with its format and filter, if any.
      def stdout_arguments
        format    = @options[:format]
        arguments = "io: $stdout, formatter: #{format && format != ':default' ? format : ':default'}"
        arguments += ", filter: #{@options[:filter]}" if @options[:filter]
        arguments
      end

      def file_arguments
        # The engine's default log file: config.paths["log"] (log/<environment>.log unless
        # config/application.rb sets another), read when the block runs, so absolute, under Rails.root,
        # and of the environment that runs, also when another environment's file loads this one, such as
        # a staging.rb that starts with `require_relative "production"`. Rails Semantic Logger gives its
        # name as Semantic Logger reads it (see RailsSemanticLogger.default_log_file_name).
        arguments = %(file_name: RailsSemanticLogger.default_log_file_name(config), formatter: #{file_formatter})
        arguments += ", filter: #{@options[:filter]}" if @options[:filter]
        arguments
      end

      # The engine formats the log file with `format`, in color with `ap_options` when it is :default.
      def file_formatter
        format = @options[:format]
        return format if format && format != ":default"
        return source(RailsSemanticLogger.default_file_formatter(colorize: @colorize)) unless @options[:ap_options]
        return ":default" unless @colorize

        "{color: {ap: #{@options[:ap_options]}}}"
      end

      # The Ruby source of a formatter: a Hash of Symbols, or a Symbol, written as an application would.
      def source(value)
        case value
        when Hash   then "{#{value.map { |key, item| "#{key}: #{source(item)}" }.join(', ')}}"
        when Symbol then ":#{value}"
        else value.inspect
        end
      end

      # Prefixes the line with a comment marker when the appender is turned off.
      def line(text, active: true) = active ? text : "# #{text}"
    end
  end
end
