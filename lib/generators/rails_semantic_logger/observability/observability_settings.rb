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
      # The statements that apply only sometimes: a condition, of their own (`... if`) or around them
      # (`if ... end`, `case`, `cond ? a : b`, `cond && a`).
      CONDITIONS = %i[if unless if_mod unless_mod case ifop binary].freeze

      # Returns [Array<Symbol>] what the file always sends to OTLP, of :logs (an OTLP log appender) and
      # :metrics (an OTLP metric appender): one that `config.semantic_logger.add_appender` adds, or `add`
      # in an appenders block (not `add_server` or `add_console`, which apply only sometimes), each at the
      # top level of the settings and of its block, with no condition of its own.
      def sends_to_otlp = always_added.flat_map { |statement| otlp_kinds(statement) }.uniq

      # Returns [Array<Symbol>] what the file sends to OTLP at all, of :logs and :metrics, including
      # through an appender that applies only sometimes, such as `add_server(metric: :otlp)` or one
      # with a condition. One that the file already has is not added again, which would send twice.
      def mentions_otlp
        otlp_kinds(code_lines.join)
      end

      # Returns [Array<Symbol>] what the file sends to OTLP, of :logs and :metrics, in the statements at
      # the top level of its settings that have no condition of their own (see CONDITIONS), including
      # through an appender in them that applies only sometimes, such as `add_server(metric: :otlp)`.
      # For config/application.rb, whose settings apply to every environment: an appender inside a
      # condition there, such as `if Rails.env.production?`, is taken as another environment's.
      def mentions_otlp_without_condition
        @lines.each_index.flat_map do |index|
          # At the top level itself, not the `class Application` or `.configure do` that holds it.
          next [] if blank?(code_lines[index]) || indentation(@lines[index]) != top_indentation

          last      = statement_end(index)
          statement = without_comments(@lines[index..last].join)
          CONDITIONS.include?(Ripper.sexp(statement)&.dig(1, 0, 0)) ? [] : otlp_kinds(code_lines[index..last].join)
        end.uniq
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

      # Whether the file declares appenders always: at the top level of its settings, without a
      # condition. Then more appenders declared in a block of their own add to them, rather than turn
      # off the default appenders where the condition does not hold.
      def always_declares_appenders?
        @lines.each_index.any? do |index|
          code_lines[index].match?(APPENDERS) && top_level?(index) &&
            !conditional?(without_comments(@lines[index..statement_end(index)].join))
        end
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
      # adds: `config.semantic_logger.add_appender`, or `add` in an appenders block, each at the top
      # level of the settings and of its block, with no condition of its own.
      def always_added
        @always_added ||= @lines.each_index.flat_map do |index|
          line = code_lines[index]
          next [] if blank?(line) || !top_level?(index)

          if line.match?(ADD_APPENDER)
            statement = without_comments(@lines[index..statement_end(index)].join)
            conditional?(statement) ? [] : [statement]
          elsif line.match?(APPENDERS)
            block_adds(index)
          else
            []
          end
        end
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
