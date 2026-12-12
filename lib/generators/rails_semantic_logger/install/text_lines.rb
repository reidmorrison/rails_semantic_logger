require "ripper"

module RailsSemanticLogger
  module Generators
    # The lines of Ruby source that are text rather than code: the body of a heredoc, of a multi-line
    # String or of a multi-line word list (`%w[...]`), its end, an `=begin ... =end` comment, and
    # everything from `__END__` on, so that a `config.logger = ...` there is no setting. It asks Ripper
    # which token each line starts with.
    #
    # It also gives the code alone, line by line, for the questions about a file that read its lines.
    class TextLines
      # The tokens that a line starts with when it is text (`on_ignored_sp` is the indentation that
      # `<<~` removes from a heredoc's body, and `on_words_sep` the space between the words of a list).
      TEXT_TOKENS = %i[
        on_tstring_content on_ignored_sp on_heredoc_end on_words_sep on_embdoc_beg on_embdoc on_embdoc_end
      ].freeze
      # The tokens of a comment, `# ...` or `=begin ... =end`.
      COMMENT_TOKENS = %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end].freeze

      def initialize(lines)
        @text   = Array.new(lines.size, false)
        @tokens = Ripper.lex(lines.join)
        @tokens.each { |token| mark(*token) }
      end

      # Whether the line, by its index, is text.
      def include?(index) = @text[index]

      # Returns [Array<String>] each line of code without its comments, and an empty line where the
      # line is text, so that a setting named in a comment, a heredoc or after `__END__` is not read as
      # one. A String on a line of code stays.
      def code_lines
        @code_lines ||= begin
          lines = @tokens.map { |(line, _), type, token| code(line - 1, type, token) }.join.lines
          # Ripper reads nothing after `__END__`.
          lines.fill("\n", lines.size...@text.size)
        end
      end

      private

      # Marks each line whose start the token covers: one that starts at the start of its line, or that
      # started on an earlier line. Everything from `__END__` on is text.
      def mark((line, column), type, source, *)
        return ((line - 1)...@text.size).each { |index| @text[index] = true } if type == :on___end__
        return unless TEXT_TOKENS.include?(type)

        first = column.zero? ? line - 1 : line
        last  = line - 1 + source.count("\n") - (source.end_with?("\n") ? 1 : 0)
        (first..[last, @text.size - 1].min).each { |index| @text[index] = true }
      end

      # The code of a token that starts on the line: nothing but its line breaks when it is a comment or
      # starts on a line of text, and only its first line when it goes on into lines of text, as the
      # content of a multi-line String does.
      def code(index, type, token)
        return token.gsub(/[^\n]/, "") if COMMENT_TOKENS.include?(type) || type == :on___end__ || include?(index)

        first, rest = token.split(/(?<=\n)/, 2)
        "#{first}#{rest.to_s.gsub(/[^\n]/, '')}"
      end
    end
  end
end
