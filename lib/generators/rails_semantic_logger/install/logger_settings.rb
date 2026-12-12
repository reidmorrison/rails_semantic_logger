require "ripper"
require_relative "arguments"
require_relative "removal"
require_relative "settings_file"

module RailsSemanticLogger
  module Generators
    # The logger settings in one Rails configuration file, such as config/environments/production.rb.
    #
    # Knows which of them Rails Semantic Logger ignores or refuses, and removes them:
    # - `config.logger = ...`, which Rails Semantic Logger replaces, including the multi-line form
    #   of Rails 7.2 (`ActiveSupport::Logger.new(STDOUT).tap { ... }.then { ... }`), and each call on
    #   it, such as `config.logger.level = :info`, which would fail without it, as `config.logger` is
    #   nil while the settings run;
    # - `config.log_formatter = ...`, which it never reads, and each call on it;
    # - the `if ENV["RAILS_LOG_TO_STDOUT"].present?` block of Rails 6 and 7.0, when it does nothing else;
    # - commented-out examples of another Rails logger, such as Syslog::Logger, and the comments
    #   directly above each removed setting;
    # - and, when asked to convert them, the deprecated appender options
    #   (Options::DEPRECATED_APPENDER_OPTIONS) and `config.semantic_logger.add_appender(...)`, keeping
    #   the value of each, since an application that lists its appenders lists those too;
    # - and, when told that the appenders are always declared, the deprecated appender options, which
    #   then had no effect, saying so.
    #
    # It keeps `config.log_level` and `config.log_tags`, which Rails Semantic Logger reads. It removes
    # only the settings of the file's top level, each a statement of its own: one inside a condition, or
    # with a condition of its own, applies only sometimes, and one that shares its line with another
    # statement cannot be removed alone, so each is left in place, and reported with what the
    # application should do about it. It also keeps `config.logger` and `config.log_formatter` while a
    # line that stays reads them, such as `config.logger.level = :debug if ENV["DEBUG"]`, which would
    # fail without them. Rails Semantic Logger ignores both, so keeping them is harmless.
    # It reads the file through SettingsFile.
    class LoggerSettings < SettingsFile
      # text:      [String] the text without the settings it removed.
      # removed:   [Array<Removed>] each line it removed.
      # options:   [Hash] the value of each deprecated appender option, by name, as Ruby source.
      # appenders: [Array<String>] the arguments of each `config.semantic_logger.add_appender` it removed.
      # left:      [Array<Left>] each setting it left in place, in the order of the file.
      # unmoved:   [Array<String>] those of them that an appenders block would override or repeat: a
      #            deprecated appender option, which the engine ignores once appenders are declared, or
      #            an appender that writes to the screen, as the block's screen lines do.
      # stdout:    [true|false] whether the file's `config.logger`, the last one at the top level without
      #            a condition, wrote to standard output, as Rails 7.1 and later write in production.
      Result = Struct.new(:text, :removed, :options, :appenders, :left, :unmoved, :stdout, keyword_init: true)

      # A line that it removed, and, on the first line of a setting, what the application should know
      # about its removal, or nil: why a deprecated appender option had no effect (IGNORED_OPTION), or
      # how to log to stdout as a RAILS_LOG_TO_STDOUT block did (STDOUT_WHILE_SET).
      Removed = Struct.new(:line, :reason)

      # A setting that it left in place, and what the application should do about it.
      Left = Struct.new(:setting, :advice)

      # What the application should do about each setting that it leaves in place, by what it sets.
      MOVE           = "move it into config.rails_semantic_logger.appenders".freeze
      MOVE_OPTION    = "move it into config.rails_semantic_logger.appenders, as v6 removed this option".freeze
      SET_LOGGER     = "remove it, as Rails Semantic Logger ignores config.logger, and declare where the logs go " \
                       "in config.rails_semantic_logger.appenders".freeze
      CALL_LOGGER    = "remove it, as Rails Semantic Logger replaces config.logger".freeze
      SET_LEVEL      = "set config.log_level instead, as Rails Semantic Logger replaces config.logger".freeze
      SET_FORMATTER  = "remove it, as Rails Semantic Logger ignores config.log_formatter, and give the appenders " \
                       "their formatter in config.rails_semantic_logger.appenders".freeze
      CALL_FORMATTER = "remove it, as Rails Semantic Logger ignores config.log_formatter".freeze
      READ           = "change the lines that read what it sets, then remove it, as Rails Semantic Logger " \
                       "ignores it".freeze
      COLORS         = "choose the log file's formatter in config.rails_semantic_logger.appenders instead".freeze
      STDOUT_BLOCK   = "declare where it sends the logs in config.rails_semantic_logger.appenders, and remove " \
                       "the logger settings inside it".freeze
      SHARED_LINE    = "give each statement of its line a line of its own, then run the generator again".freeze
      NO_EFFECT      = "remove it: v6 removed this option, which had no effect since appenders are declared".freeze

      # Why it removed a deprecated appender option while the appenders are always declared.
      IGNORED_OPTION = "it had no effect, since appenders are declared".freeze
      # What the RAILS_LOG_TO_STDOUT block that it removed did, and how to do it in the appenders block.
      STDOUT_WHILE_SET = "it logged to stdout while RAILS_LOG_TO_STDOUT was set: to log to stdout, declare " \
                         "appenders.add(io: $stdout, formatter: :default) in " \
                         "config.rails_semantic_logger.appenders".freeze

      # The options that turn an appender on or off, converted only when set to a literal true or false.
      SWITCHES = %i[add_file_appender console_logger].freeze

      IGNORED = /\A\s*config\.(?:logger|log_formatter)\s*(?:(?:\|\|)?=(?![=~])|&?\.)/
      # The assignment of a setting that Rails Semantic Logger ignores, and the name of the setting.
      ASSIGNS = /\A\s*config\.(?<name>logger|log_formatter)\s*(?:\|\|)?=(?![=~])/
      # A use of one of them other than its assignment, anywhere on a line of code: a call on it, such as
      # `config.logger.level = :info`, or a read of it, such as `MyGem.logger = config.logger`.
      READS = /\bconfig\s*&?\.\s*(?<name>logger|log_formatter)\b(?!\s*(?:\|\|)?=(?![=~]))/
      SETS_LEVEL = /\A\s*config\.logger\s*&?\.\s*level\s*=(?![=~])/
      DEPRECATED_OPTION =
        /\A\s*config\.rails_semantic_logger\.(#{Options::DEPRECATED_APPENDER_OPTIONS.join('|')})\s*=\s*(.*)\z/m
      ADD_APPENDER     = /\A\s*config\.semantic_logger\.add_appender\b/
      APPENDER_ARGS    = /\A\s*config\.semantic_logger\.add_appender\s*(?:\((?<args>.*)\)|\s(?<args>.*))\z/m
      LOG_TO_STDOUT    = /\A(\s*)(?:if|unless)\b.*RAILS_LOG_TO_STDOUT/
      COMMENTED_LOGGER = %r{\A\s*#\s*(?:config\.logger\s*=|require\s+["']syslog/logger["'])}
      APPENDERS        = /config\.rails_semantic_logger\.appenders\b/
      COLORIZE         = /\A\s*config\.colorize_logging\s*=/
      COLORIZE_LITERAL = /\Aconfig\.colorize_logging\s*=\s*(true|false)\z/
      # What may set where the log file goes: any use of `paths` (`config.paths`, or `paths`, which the
      # application delegates to its config, on any receiver), such as `paths["log"] = ...`, `.unshift`,
      # `.add("log")`, `send(:paths)`, or `paths` given to a block or a variable, except a read of
      # `paths["log"]`, a use of another named path, a `paths.add` of another one, a `paths:` keyword,
      # and an `@paths` or `$paths` variable. It is matched against the whole file without its comments
      # and without the `paths` of a namespace of the config (CONFIG_NAMESPACE_PATHS), so that a call
      # continued on the next line counts. Erring toward a setting only leaves an environment
      # unchanged, and reported.
      LOG_PATH = /
        (?<![@$])\bpaths\b(?!:(?!:))
        (?!\s*\[\s*["']log["']\s*\]\s*&?\.\s*
          (?:first|last|expanded|existent|existent_directories|to_a|each|glob|paths|children)\b(?!\s*=[^=]))
        (?!\s*\[\s*["'](?!log["'])[^"']*["']\s*\])
        (?!\s*&?\.\s*add\b[ \t]*\(?[ \t]*["'](?!log["']))
      /x
      # The `paths` of a namespace of the config, such as `config.assets.paths` or
      # `Rails.configuration.assets.paths`, which are not the application's paths, so cannot set where
      # the log file goes.
      CONFIG_NAMESPACE_PATHS = /\bconfig(?:uration)?\s*&?\.\s*(?!paths\b)\w+\s*&?\.\s*paths\b/
      SCREEN = /\bio:\s*(?:\$stdout|\$stderr|STDOUT|STDERR)\b/
      # Standard output, as a logger's source names it.
      STDOUT_IO = /\bSTDOUT\b|\$stdout\b/

      # What the RAILS_LOG_TO_STDOUT block of Rails 6 and 7.0 holds. A block that holds anything else,
      # such as `config.rails_semantic_logger.add_file_appender = false`, is left in place.
      LOG_TO_STDOUT_LINE = /
        \A\s*(?:\#|end\b|config\.(?:logger|log_formatter)\s*=|config\.logger\.|logger(?:\.formatter)?\s*=|
          (?:\$stdout|STDOUT)\.sync\s*=)
      /x

      # Whether the file declares appenders through `config.rails_semantic_logger.appenders`.
      def declares_appenders?
        code_lines.any? { |line| line.match?(APPENDERS) }
      end

      # Whether the file always declares appenders: at the top level of its settings, without a
      # condition. Then the deprecated appender options have no effect where it applies, and more
      # appenders declared in a block of their own add to its own, rather than turn off the default
      # appenders where a condition does not hold.
      def always_declares_appenders?
        @lines.each_index.any? do |index|
          code_lines[index].match?(APPENDERS) && top_level?(index) &&
            !conditional?(without_comments(@lines[index..statement_end(index)].join))
        end
      end

      # Whether the arguments of an appender write to the screen: stdout or stderr.
      def self.screen_appender?(args)
        args.match?(SCREEN)
      end

      # Whether the file adds an appender that writes to the screen with
      # `config.semantic_logger.add_appender`.
      # Only an unconditional one at the top level counts: one with a condition writes to the screen
      # only sometimes.
      def adds_screen_appender?
        @lines.each_index.any? do |index|
          next false unless code_lines[index].match?(ADD_APPENDER) && top_level?(index)

          statement = without_comments(@lines[index..statement_end(index)].join)
          !conditional?(statement) && self.class.screen_appender?(statement)
        end
      end

      # Whether the file decides anything about its appenders: declares them, sets a deprecated appender
      # option, adds an appender that writes to the screen, sets where the log file goes, or sets
      # `config.colorize_logging` to any value, anywhere (even `true` overrides a `false` in the file
      # that it loads).
      # An appenders block in a file that it loads, such as production.rb for a staging.rb that starts
      # with `require_relative "production"`, would add to, override or repeat them.
      def sets_own_appenders?
        declares_appenders? || sets_log_path? ||
          @lines.each_index.any? { |index| appender_setting?(index) || code_lines[index].match?(COLORIZE) }
      end

      # Whether the file sets where the log file goes, `config.paths["log"]`, which an appenders block
      # above it would read before it is set.
      def sets_log_path?
        code_lines.join.gsub(CONFIG_NAMESPACE_PATHS, "config").match?(LOG_PATH)
      end

      # Returns [true|false|nil] what the file sets `config.colorize_logging` to: the last literal true
      # or false at the top level of its settings, without a condition, or nil when it sets none.
      # Colorized logging is on unless it is false, and when off makes the default log file plain text.
      def colorize_logging
        @lines.each_index.reverse_each do |index|
          next unless code_lines[index].match?(COLORIZE) && top_level?(index)

          value = without_comments(@lines[index..statement_end(index)].join)[COLORIZE_LITERAL, 1]
          return value == "true" if value
        end
        nil
      end

      # Returns [Result] the text without the settings that Rails Semantic Logger ignores or refuses.
      #
      # convert:  [true|false] whether the file's appenders will be listed, so that it removes each
      #           deprecated appender option and `config.semantic_logger.add_appender`, keeping their
      #           values for the list. Otherwise it leaves the options in place, and reports them, for
      #           the application to carry into its appenders, as v6 refuses them.
      # declared: [true|false] whether appenders are always declared wherever the file applies (see
      #           #always_declares_appenders?), so that its deprecated appender options had no effect,
      #           and it removes them, with or without a condition of their own.
      def clean(convert: false, declared: false)
        @removed     = Array.new(@lines.size, false)
        @result      = Result.new(options: {}, appenders: [], unmoved: [])
        @left        = {}
        @reasons     = {}
        @assignments = []
        @logger      = nil
        @convert     = convert
        @declared    = declared
        index        = 0
        index        = visit(index) + 1 while index < @lines.size
        keep_read_assignments

        removal         = Removal.new(@lines, @removed)
        @result.text    = removal.text
        @result.left    = @left.sort.map(&:last)
        @result.stdout  = @logger&.match?(STDOUT_IO) || false
        @result.removed = @lines.each_index.select { |i| removal.include?(i) }.map do |i|
          Removed.new(@lines[i], @reasons[i])
        end
        @result
      end

      private

      # Handles the setting that starts at the line, if any, and returns the index of its last line.
      def visit(index)
        line = @lines[index]
        return index if text?(index)

        if (match = line.match(LOG_TO_STDOUT))
          log_to_stdout(index, match[1])
        elsif setting?(line)
          setting(index)
        elsif line.match?(COLORIZE)
          colorize(index)
        else
          remove(index, index) if line.match?(COMMENTED_LOGGER)
          index
        end
      end

      # Whether the line starts a setting that it removes, when it can.
      def setting?(line)
        line.match?(IGNORED) || line.match?(DEPRECATED_OPTION) || (@convert && line.match?(ADD_APPENDER))
      end

      # Removes a block that only sets the Rails logger, and leaves one that holds another setting that
      # it removes, which it cannot remove alone. A block that holds none, such as one that declares
      # appenders, is read as any other: line by line.
      def log_to_stdout(index, indent)
        last = ((index + 1)...@lines.size).find { |i| @lines[i].match?(/\A#{indent}end\b/) }
        return index unless last

        body = (index + 1)..last
        if top_level?(index) && body.all? { |i| blank?(@lines[i]) || @lines[i].match?(LOG_TO_STDOUT_LINE) }
          names = body.filter_map { |i| @lines[i][ASSIGNS, :name] }.uniq
          @assignments << [index, last, names] if names.any?
          stdout = @lines[index].match?(/\A\s*if\b/) && body.any? { |i| code_lines[i].match?(STDOUT_IO) }
          @reasons[index] = STDOUT_WHILE_SET if stdout
          return remove(index, last)
        end
        return index unless body.any? { |i| setting?(code_lines[i]) }

        leave(index, last, STDOUT_BLOCK)
      end

      def setting(index)
        last      = statement_end(index)
        statement = without_comments(@lines[index..last].join)
        return leave(index, last, advice(statement)) unless top_level?(index)
        return leave(index, last, SHARED_LINE) if several_statements?(statement)
        return ignored_option(index, last) if @declared && statement.match?(DEPRECATED_OPTION)
        return leave(index, last, advice(statement)) if conditional?(statement)

        if (option = statement.match(DEPRECATED_OPTION))
          name  = option[1].to_sym
          value = option[2].strip
          return leave(index, last, MOVE_OPTION) unless @convert && convertible?(name, value)

          @result.options[name] = value
        elsif statement.match?(ADD_APPENDER)
          args = statement.match(APPENDER_ARGS)&.[](:args)
          return leave(index, last, MOVE) unless args && Arguments.new(args).movable?

          @result.appenders << args.strip
        elsif (assignment = statement.match(ASSIGNS))
          assigned(index, last, assignment[:name], statement)
        end
        remove(index, last)
      end

      # Remembers an assignment that it removes, to put it back while a line that stays reads what it
      # sets (see #keep_read_assignments), and the last `config.logger`.
      def assigned(index, last, name, statement)
        @assignments << [index, last, [name]]
        @logger = statement if name == "logger"
      end

      # Removes a deprecated appender option, which had no effect, since the appenders are declared.
      def ignored_option(index, last)
        @reasons[index] = IGNORED_OPTION
        remove(index, last)
      end

      # What the application should do about a setting that it leaves in place.
      def advice(statement)
        case statement
        when DEPRECATED_OPTION       then @declared ? NO_EFFECT : MOVE_OPTION
        when ADD_APPENDER            then MOVE
        when ASSIGNS                 then Regexp.last_match(:name) == "logger" ? SET_LOGGER : SET_FORMATTER
        when SETS_LEVEL              then SET_LEVEL
        when /\A\s*config\.logger\b/ then CALL_LOGGER
        else CALL_FORMATTER
        end
      end

      # Puts back each assignment of `config.logger` or `config.log_formatter` that it removed, and that
      # a line of code that stays reads, such as `config.logger.level = :debug if ENV["DEBUG"]`, which
      # would fail without it, and leaves it in place. A block that it puts back may read another.
      def keep_read_assignments
        loop do
          read = @lines.each_index.reject { |i| @removed[i] }.flat_map { |i| code_lines[i].scan(READS).flatten }
          kept = @assignments.select { |(_, _, names)| names.intersect?(read) }
          return if kept.empty?

          kept.each do |(first, last, _)|
            (first..last).each { |i| @removed[i] = false }
            leave(first, last, READ)
          end
          @assignments -= kept
        end
      end

      # Leaves `config.colorize_logging` in place. One that does not plainly turn colors on or off
      # everywhere, such as `= false if ENV["CI"]`, decides the log file's formatter only sometimes,
      # which the formatter written in the appenders block cannot follow.
      def colorize(index)
        last      = statement_end(index)
        statement = without_comments(@lines[index..last].join)
        literal   = statement.match?(COLORIZE_LITERAL)
        return last if top_level?(index) && !conditional?(statement) && literal

        leave(index, last, COLORS)
        @result.unmoved << @left[index].setting
        last
      end

      def remove(first, last)
        (first..last).each { |i| @removed[i] = true }
        last
      end

      def leave(first, last, advice)
        setting      = @lines[first..last].join.strip
        @left[first] = Left.new(setting, advice)
        @result.unmoved << setting if (first..last).any? { |index| appender_setting?(index) }
        last
      end

      # Whether the line sets a deprecated appender option, or starts a statement that adds an appender
      # that writes to the screen, either of which an appenders block would override or repeat.
      def appender_setting?(index)
        line = code_lines[index]
        return true if line.match?(DEPRECATED_OPTION)

        line.match?(ADD_APPENDER) &&
          self.class.screen_appender?(without_comments(@lines[index..statement_end(index)].join))
      end

      # Whether the value of a deprecated option can be carried into the appenders block: a switch only
      # when it is a literal true or false, and any value only when it names no local variable.
      def convertible?(name, value)
        return %w[true false].include?(value) if SWITCHES.include?(name)

        Arguments.new(value).movable?
      end
    end
  end
end
