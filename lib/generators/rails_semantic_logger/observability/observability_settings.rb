require_relative "../install/logger_settings"

module RailsSemanticLogger
  module Generators
    # The settings of config/environments/development.rb or config/application.rb, as the
    # observability generator asks about them: whether they already send to OTLP or name the
    # application, and where the OTLP appenders can go.
    #
    # It adds these questions to LoggerSettings, which reads the file through SettingsFile: its top
    # level, its statements, and their conditions.
    class ObservabilitySettings < LoggerSettings
      # The start of an appenders block that more appenders can be added to.
      APPENDERS_DO = /
        ^(?<indent>[ \t]*)config\.rails_semantic_logger\.appenders\ do\ \|(?<name>\w+)\|[ \t]*(?:\#.*)?\r?\n
      /x
      # An appender that the file adds as it runs: with `config.semantic_logger.add_appender`, or
      # `SemanticLogger.add_appender`, as `config.semantic_logger` is SemanticLogger.
      ADDS_APPENDER = /\A\s*(?:config\.semantic_logger|(?:::)?SemanticLogger)\.add_appender\b/
      # A block that every process runs as the application boots.
      INITIALIZE_BLOCK = /\A\s*config\.(?:before|after)_initialize\s+do\b/
      # The start of a statement that can hold the settings around them, such as the `module` and the
      # `class Application` of config/application.rb, or a `module` around an environment's settings.
      HOLDER = /\A\s*(?:module|class)\s/
      # The statements that apply under a condition, by the value of the condition under which they do
      # not apply: an `if`, `... if` or `cond && a` when it is false, an `unless`, `... unless` or
      # `cond || a` when it is true.
      SKIPPED_WHEN = {
        if: false, if_mod: false, "&&": false, and: false, unless: true, unless_mod: true, "||": true, or: true
      }.freeze

      # Returns [Array<Symbol>] what the file always sends to OTLP, of :logs (an OTLP log appender) and
      # :metrics (an OTLP metric appender): one that `config.semantic_logger.add_appender` or
      # `SemanticLogger.add_appender` adds, in a statement at the top level of the settings or outside
      # the class that holds them (see #top_statements), or at the top level of a
      # `config.before_initialize do` or `config.after_initialize do` block there, or `add` in an
      # appenders block (not `add_server` or `add_console`, which apply only sometimes), with no
      # condition of its own.
      def sends_to_otlp = always_added.flat_map { |statement| otlp_kinds(statement) }.uniq

      # Returns [Array<Symbol>] what the file sends to OTLP at all, of :logs and :metrics, including
      # through an appender that applies only sometimes, such as `add_server(metric: :otlp)` or one
      # with a condition. One that the file already has is not added again, which would send twice.
      def mentions_otlp
        otlp_kinds(code_lines.join)
      end

      # Returns [Array<Symbol>] what the file may send to OTLP in development, of :logs and :metrics:
      # what the statements at the top level of its settings send at all, and those outside the
      # `module` and `class Application` that hold them, such as a `SemanticLogger.add_appender` before
      # `module Shop`, including through an appender that applies only sometimes, such as
      # `add_server(metric: :otlp)`, except a statement that plainly applies only in other environments
      # (see #other_environments_only?). For config/application.rb, whose settings apply to every
      # environment.
      def mentions_otlp_in_development
        kinds = []
        top_statements.each do |index|
          last   = statement_end(index)
          kinds |= otlp_kinds(code_lines[index..last].join) unless other_environments_only?(@lines[index..last].join)
        end
        kinds
      end

      # Whether an OTLP metric appender that the file always adds (see #sends_to_otlp) sends Semantic
      # Logger's own metrics: with `internal_metrics: true`, or, when it does not say, as the appenders
      # block gives one by default (see RailsSemanticLogger::Appenders.internal_metrics_by_default?).
      # Any other value of `internal_metrics:`, such as one read from the environment, may be false, and
      # one added with `add_appender` keeps Semantic Logger's own default, off.
      def sends_internal_metrics?
        always_added.any? do |statement|
          next false unless otlp_kinds(statement).include?(:metrics)
          next statement.match?(/\binternal_metrics:\s*true\b/) if statement.match?(/\binternal_metrics:/)
          next false if statement.match?(/\badd_appender\b/)

          statement.match?(/\bmetric:\s*:otlp\b/) && RailsSemanticLogger::Appenders.internal_metrics_by_default?(:otlp)
        end
      end

      # Returns [String|nil] the text with lines added at the end of its appenders block, and `after` after
      # the block, in the file's line endings, or nil when it has no `appenders do |name|` block at the
      # top level of its settings (one inside a condition applies only sometimes). Yields the block's
      # indentation and the name of its block variable, for the lines to add.
      def with_appenders_added(after: "")
        text  = @lines.join
        start = text.to_enum(:scan, APPENDERS_DO).map { Regexp.last_match }.find do |match|
          index = text[0...match.begin(0)].count("\n")
          !text?(index) && top_level?(index) &&
            !conditional?(without_comments(@lines[index..statement_end(index)].join))
        end
        return unless start

        indent = start[:indent]
        close  = text.match(/^#{Regexp.escape(indent)}end\b.*\r?\n/, start.end(0))
        return unless close

        eol = start[0].end_with?("\r\n") ? "\r\n" : "\n"
        lines = yield(indent, start[:name]).gsub(/\r?\n/, eol)
        text[0...close.begin(0)] + lines + close[0] + after.gsub(/\r?\n/, eol) + text[close.end(0)..]
      end

      # Whether the file always names the application: `config.semantic_logger.application = ...` at
      # the top level of its settings, with no condition.
      def names_application?
        @lines.each_index.any? do |index|
          code_lines[index].match?(/\A\s*config\.semantic_logger\.application\s*=/) && top_level?(index) &&
            !conditional?(without_comments(@lines[index..statement_end(index)].join))
        end
      end

      private

      # Returns [Array<String>] the statements, without comments, of each appender that the file always
      # adds (see #sends_to_otlp).
      def always_added
        @always_added ||= top_statements.flat_map do |index|
          line = code_lines[index]
          if line.match?(ADDS_APPENDER)
            unconditional(index)
          elsif line.match?(APPENDERS)
            block_adds(index)
          elsif line.match?(INITIALIZE_BLOCK)
            initialize_adds(index)
          else
            []
          end
        end
      end

      # Returns [Array<Integer>] the first line of each statement at the top level of the settings, in
      # every `.configure do` block of the file that has no condition of its own (see #holds_settings?),
      # and of each statement outside the `class Application` that holds them and the `module` around
      # it, such as a `SemanticLogger.add_appender` before `module Shop`: never a line inside another
      # statement, such as the body of an `if` outside the class, nor one that opens or closes a block
      # that holds the settings, whose statement is all of them.
      def top_statements
        @top_statements ||= begin
          starts = []
          index  = 0
          while index < @lines.size
            line = code_lines[index]
            if blank?(line) || line.strip == "end" || indentation(@lines[index]) > top_indentation ||
               holds_settings?(index)
              index += 1
              next
            end

            starts << index
            index = statement_end(index) + 1
          end
          starts
        end
      end

      # Whether the statement that starts at the line holds settings, with no condition of its own: a
      # `.configure do` block, such as a second one after the first in an environment's file, or one
      # after the `class Application` of config/application.rb, or a `module` or `class` around the
      # settings, such as the `module` and the `class Application` of config/application.rb. A
      # statement with a condition, such as `Rails.application.configure do ... end if
      # Rails.env.production?` or `module Shop ... end if ENV["OTLP"]`, or an `if` around the settings,
      # applies only sometimes: it is one statement, with all that it holds.
      def holds_settings?(index)
        line   = code_lines[index]
        opener = settings_opener
        holder = line.match?(CONFIGURE) ||
                 (line.match?(HOLDER) && !opener.nil? && index <= opener && statement_end(index) >= opener)
        holder && !conditional?(without_comments(@lines[index..statement_end(index)].join))
      end

      # The statement that starts at the line, without comments, unless it has a condition of its own.
      def unconditional(index)
        statement = without_comments(@lines[index..statement_end(index)].join)
        conditional?(statement) ? [] : [statement]
      end

      # The appenders that the `config.before_initialize do` or `config.after_initialize do` block that
      # starts at the line adds at the top level of its body, each with no condition of its own, or none
      # when the block has a condition.
      def initialize_adds(index)
        last = statement_end(index)
        return [] if conditional?(without_comments(@lines[index..last].join))

        inner = ((index + 1)...last).reject { |i| blank?(code_lines[i]) }
        depth = inner.map { |i| indentation(@lines[i]) }.min
        inner.flat_map do |i|
          indentation(@lines[i]) == depth && code_lines[i].match?(ADDS_APPENDER) ? unconditional(i) : []
        end
      end

      # Whether the statement plainly applies only in environments other than development: it has a
      # condition, of its own or around it, from Rails.env alone, under which it does not apply in
      # development, and no `else` or `elsif`, such as `if Rails.env.production?`,
      # `... if Rails.env == "staging"` or `unless Rails.env.local?`.
      def other_environments_only?(source)
        type, condition = condition_of(Ripper.sexp(without_comments(source))&.dig(1, 0))
        !type.nil? && in_development?(condition) == SKIPPED_WHEN[type]
      end

      # Returns [Array|nil] the kind of the statement (see SKIPPED_WHEN) and its condition, when it
      # applies under a condition and has no `else` or `elsif`.
      def condition_of(node)
        case node
        in [:if | :unless, _, _, nil] | [:if_mod | :unless_mod, _, _] then node.first(2)
        in [:binary, condition, :"&&" | :and | :"||" | :or => operator, _] then [operator, condition]
        else nil
        end
      end

      # Whether the condition holds in development, from Rails.env alone: true or false, such as for
      # `Rails.env.local?` or `Rails.env != "development"`, or nil when it cannot tell, such as for
      # `ENV["OTLP"]` or `Rails.env.in?(names)`.
      def in_development?(node)
        case node
        in [:paren, [inner]] then in_development?(inner)
        in [:unary, :! | :not, operand] then negate(in_development?(operand))
        in [:binary, left, :"&&" | :and, right] then both(in_development?(left), in_development?(right))
        in [:binary, left, :"||" | :or, right] then either(in_development?(left), in_development?(right))
        in [:binary, left, :== | :!= => operator, right] then compare_environment(left, operator, right)
        in [:call, receiver, _, [:@ident, /\?\z/ => name, _]] if rails_env?(receiver)
          %w[development? local?].include?(name)
        else nil
        end
      end

      # Whether `Rails.env == "name"` (or `!=`), in either order, holds in development, or nil when the
      # comparison is not of Rails.env with a plain string.
      def compare_environment(left, operator, right)
        name   = string_literal(right) if rails_env?(left)
        name ||= string_literal(left) if rails_env?(right)
        return if name.nil?

        (name == "development") == (operator == :==)
      end

      def rails_env?(node) = node in [:call, [:var_ref | :top_const_ref, [:@const, "Rails", _]], _, [:@ident, "env", _]]

      def string_literal(node)
        case node
        in [:string_literal, [:string_content, [:@tstring_content, value, _]]] then value
        else nil
        end
      end

      def negate(value) = value.nil? ? nil : !value

      # Either value, of true, false, or nil when unknown: true when either is true.
      def either(left, right) = negate(both(negate(left), negate(right)))

      # Both values, of true, false, or nil when unknown: false when either is false.
      def both(left, right)
        return false if left == false || right == false

        left && right ? true : nil
      end

      # The `add` statements of the appenders block that starts at the line, each with no condition of
      # its own, or none when the block has a condition.
      def block_adds(index)
        last = statement_end(index)
        return [] if conditional?(without_comments(@lines[index..last].join))
        return one_line_block_adds(code_lines[index].strip) if last == index

        name  = code_lines[index][/\|\s*(\w+)\s*\|/, 1]
        inner = ((index + 1)...last).reject { |i| blank?(code_lines[i]) }
        return [] unless name && inner.any?

        depth = indentation(@lines[inner.first])
        inner.flat_map do |i|
          next [] unless indentation(@lines[i]) == depth && code_lines[i].match?(/\A\s*#{name}\./)

          unconditional_adds(statements(without_comments(@lines[i..statement_end(i)].join)), name)
        end
      end

      # `appenders { |a| a.add(...) }`: the `add` statements of its body, each with no condition of its
      # own.
      def one_line_block_adds(source)
        block = source.match(/\{\s*\|\s*(?<name>\w+)\s*\|(?<body>.*)\}\s*\z/m)
        block ? unconditional_adds(statements(block[:body]), block[:name]) : []
      end

      # The statements of an appenders block whose parameter is `name` that always add an appender: each
      # `add` with no condition of its own, not an `add_server` or `add_console` beside it.
      def unconditional_adds(statements, name)
        statements.select { |statement| statement.match?(/\A#{name}\.add\b(?!_)/) && !conditional?(statement) }
      end

      def otlp_kinds(source)
        logs    = source.match?(/\bappender:\s*:otlp\b|\bAppender::Otlp\b/)
        metrics = source.match?(/\bmetric:\s*:otlp\b|\bMetric::Otlp\b/)
        [(:logs if logs), (:metrics if metrics)].compact
      end
    end
  end
end
