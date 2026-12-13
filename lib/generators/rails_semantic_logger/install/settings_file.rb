require "ripper"
require_relative "file_load"
require_relative "text_lines"

module RailsSemanticLogger
  module Generators
    # A Rails settings file, such as config/environments/production.rb or config/application.rb, read
    # as Ruby: which of its lines are code (see TextLines), its top level, where each statement ends and
    # whether it has a condition of its own, where its settings start, and which environment's settings
    # it loads (see FileLoad). It works on the text line by line, and asks Ripper.
    #
    # LoggerSettings and ObservabilitySettings ask their questions about the settings through it.
    class SettingsFile
      # The start of an environment's settings, `Rails.application.configure do` or
      # `MyApp::Application.configure do`, with the comment that Rails writes first, if any.
      CONFIGURE = /
        ^[ \t]*(?:Rails\.application|[\w:]+::Application)\.configure\ do(?:[ \t]*\|\w+\|)?[ \t]*(?:\#.*)?\r?\n
        (?<comment>[ \t]*\#\ Settings\ specified\ here\ will\ take\ precedence.*\r?\n)?
      /x
      # The start of the settings of config/application.rb.
      APPLICATION_CLASS = /\A\s*class\s+\S+\s*<\s*(?:::)?Rails::Application\b/

      def initialize(text)
        @lines = text.lines
      end

      # Whether the file holds the settings of an environment: a `.configure do` block, such as
      # `Rails.application.configure do`. A helper in config/environments, such as a module that the
      # environments require, does not.
      def environment? = !configure_start.nil?

      # Returns [String|nil] the text with the block added at the start of the environment's
      # settings, after the comment that Rails writes there first and the blank line after it, in the
      # file's line endings, or nil when the file has no `.configure do` block.
      def with_block(block)
        text  = @lines.join
        start = configure_start
        return unless start

        position = start.end(0)
        if start[:comment]
          blank = text[position..][/\A[ \t]*\r?\n/]
          blank ? position += blank.size : block = "\n#{block}"
        end
        block = block.gsub(/\r?\n/, "\r\n") if start[0].end_with?("\r\n")
        text.insert(position, block)
      end

      # Whether the file loads the settings of one of the environments, such as a staging.rb that
      # starts with `require_relative "production"`, and so gets that environment's appenders too.
      # A `require`, `require_relative` or `load` counts, and an `eval` or `instance_eval` of the file
      # read, when what it loads is an environment's file (see FileLoad).
      def loads_environment?(environments)
        @lines.each_index.any? do |index|
          next false unless FileLoad.line?(code_lines[index])

          load = FileLoad.new(without_comments(@lines[index..statement_end(index)].join))
          environments.include?(load.environment)
        end
      end

      private

      # The last line of the statement that starts at the line: the first one at which the lines so far
      # parse as Ruby, unless the next line, after any comment lines, continues it with a method call
      # (`.tap` or `&.tap`). Ruby lets comment lines, not blank ones, come between the calls of a chain.
      def statement_end(index)
        (index...@lines.size).each do |last|
          next unless Ripper.sexp(@lines[index..last].join)

          following = @lines[(last + 1)..].find { |line| !comment?(line) }
          return last unless following&.lstrip&.start_with?(".", "&.")
        end
        index
      end

      def text_lines = @text_lines ||= TextLines.new(@lines)

      # Whether the line is text rather than code (see TextLines), such as the body of a heredoc.
      def text?(index) = text_lines.include?(index)

      # Each line of code, without its comments, and empty where the line is text (see TextLines).
      def code_lines = text_lines.code_lines

      # The start of the environment's settings (see CONFIGURE), on a line of code, or nil.
      def configure_start
        text = @lines.join
        text.to_enum(:scan, CONFIGURE).map { Regexp.last_match }.find do |match|
          !text?(text[0...match.begin(0)].count("\n"))
        end
      end

      # Whether the statement has a condition of its own, such as `... if ENV["JSON"]`.
      def conditional?(statement)
        %i[if_mod unless_mod].include?(Ripper.sexp(statement)&.dig(1, 0, 0))
      end

      # Whether the source holds more than one statement, such as `config.logger = nil; config.x = 1`.
      def several_statements?(source)
        (Ripper.sexp(source)&.[](1) || []).count { |node| node != [:void_stmt] } > 1
      end

      # Returns [Array<String>] the statements of the source, such as the body of a one-line block, as
      # its top-level semicolons separate them. A semicolon inside a nested block or a string
      # interpolation does not end one: the text up to it does not parse, so it is joined to what
      # follows until it does. What still does not parse at the end is the last statement, as for a
      # heredoc opened before a top-level semicolon, whose body Ripper reads after the rest of its line.
      def statements(source)
        pieces = [+""]
        Ripper.lex(source).each { |(_, type, token)| type == :on_semicolon ? pieces << +"" : pieces.last << token }
        found   = []
        pending = nil
        pieces.each do |piece|
          pending = pending ? "#{pending};#{piece}" : piece
          next unless Ripper.sexp(pending)

          found << pending
          pending = nil
        end
        found << pending if pending
        found.map(&:strip).reject(&:empty?)
      end

      # Whether the line is at the top level of the file's settings: as indented as the first line of
      # code inside its `.configure do` block, or its `class Application < Rails::Application`.
      def top_level?(index)
        indentation(@lines[index]) <= top_indentation
      end

      def top_indentation
        @top_indentation ||= begin
          opener = settings_opener
          first  = opener && ((opener + 1)...@lines.size).find { |index| !blank?(code_lines[index]) }
          code   = @lines.each_index.select { |index| code_lines[index].match?(/\A\s*config\./) }
          first ? indentation(@lines[first]) : (code.map { |index| indentation(@lines[index]) }.min || 0)
        end
      end

      # Returns [Integer|nil] the index of the line that opens the settings: the `.configure do` of an
      # environment's file, or the `class Application < Rails::Application` of config/application.rb.
      def settings_opener
        return @settings_opener if defined?(@settings_opener)

        @settings_opener = code_lines.index { |line| line.match?(CONFIGURE) || line.match?(APPLICATION_CLASS) }
      end

      def indentation(line) = line[/\A[ \t]*/].size

      # The source of a statement, without its comments or the spaces before them. Each comment keeps
      # its line breaks, which Ripper gives in the comment's token, so that the lines around it stay
      # apart: joined, a line that ends in a comment and the next one would not parse.
      def without_comments(source)
        text = +""
        Ripper.lex(source).each do |(_, type, token)|
          if TextLines::COMMENT_TOKENS.include?(type)
            text.sub!(/[ \t]+\z/, "")
            text << token.gsub(/[^\n]/, "")
          else
            text << token
          end
        end
        text.strip
      end

      def blank?(line) = line.strip.empty?

      def comment?(line) = line.lstrip.start_with?("#")
    end
  end
end
