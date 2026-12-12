require "ripper"

module RailsSemanticLogger
  module Generators
    # The lines of Ruby source that are text rather than code: the body of a heredoc or of a multi-line
    # String, its end, and an `=begin ... =end` comment, so that a `config.logger = ...` there is no
    # setting. It asks Ripper which token each line starts with.
    class TextLines
      # The tokens that a line starts with when it is text (`on_ignored_sp` is the indentation that
      # `<<~` removes from a heredoc's body).
      TEXT_TOKENS = %i[on_tstring_content on_ignored_sp on_heredoc_end on_embdoc_beg on_embdoc on_embdoc_end].freeze

      def initialize(lines)
        @text = Array.new(lines.size, false)
        Ripper.lex(lines.join).each { |token| mark(*token) }
      end

      # Whether the line, by its index, is text.
      def include?(index) = @text[index]

      private

      # Marks each line whose start the token covers: one that starts at the start of its line, or that
      # started on an earlier line.
      def mark((line, column), type, source, *)
        return unless TEXT_TOKENS.include?(type)

        first = column.zero? ? line - 1 : line
        last  = line - 1 + source.count("\n") - (source.end_with?("\n") ? 1 : 0)
        (first..[last, @text.size - 1].min).each { |index| @text[index] = true }
      end
    end
  end
end
