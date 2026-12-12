module RailsSemanticLogger
  module Generators
    # The lines that LoggerSettings removes from a settings file, and the text without them.
    #
    # With each run of removed lines it also removes the comment lines directly above it, rewords the
    # comment of Rails that no longer holds, and drops each blank line that the removal leaves beside
    # another, or at the start or end of a block. The rest of the file, its heredocs included, is
    # unchanged.
    class Removal
      COMMENTED_CODE = /\A\s*#\s*config\./
      OPENS_BLOCK    = /(?:\bdo(?:\s*\|[^|]*\|)?|\A\s*(?:class|module)\b.*)\s*\z/
      CLOSES_BLOCK   = /\A\s*end\b/

      # The comment that Rails 8 writes above `config.log_tags` and `config.logger`, which no longer
      # holds once `config.logger` is gone, and what it becomes.
      RAILS_COMMENTS = {
        "# Log to STDOUT with the current request id as a default log tag." =>
          "# Tag every log entry with the current request id."
      }.freeze

      # lines:   [Array<String>] the lines of the file.
      # removed: [Array<true|false>] whether each of them is removed.
      def initialize(lines, removed)
        @lines   = lines
        @removed = removed.dup
        remove_comments_above_removed
      end

      # Whether the line, by its index, is removed, the comments above the removed settings included.
      def include?(index) = @removed[index]

      # Returns [String] the text without the removed lines.
      def text
        kept = kept_lines
        kept = reword_rails_comments(kept) if @removed.any?
        tidy_blank_lines(kept).join
      end

      private

      # Removes the comment lines directly above each removed setting, such as "# Log to STDOUT by
      # default" above Rails 7.2's `config.logger`, stopping at a blank line, at code, and at
      # commented-out code, such as `# config.cache_store = :mem_cache_store`.
      def remove_comments_above_removed
        @lines.each_index do |i|
          next unless @removed[i] && (i.zero? || !@removed[i - 1])

          above = i - 1
          while above >= 0 && comment?(@lines[above]) && !@lines[above].match?(COMMENTED_CODE)
            @removed[above] = true
            above -= 1
          end
        end
      end

      # The lines it keeps, with a :gap where each run of removed lines was.
      def kept_lines
        @lines.each_with_index.with_object([]) do |(line, i), kept|
          if @removed[i]
            kept << :gap unless kept.last == :gap
          else
            kept << line
          end
        end
      end

      def reword_rails_comments(lines)
        lines.map do |line|
          reworded = line.is_a?(String) && RAILS_COMMENTS[line.strip]
          reworded ? line.sub(line.strip, reworded) : line
        end
      end

      # Drops a blank line that a removal left beside another blank line, the start of the file, or the
      # start or end of a block, such as where the lines that followed
      # `class Application < Rails::Application` were. Only the blank lines beside a gap.
      def tidy_blank_lines(lines)
        lines.each_with_index.with_object([]) do |(line, i), kept|
          next if line == :gap
          next if blank?(line) && i.positive? && lines[i - 1] == :gap && after_gap_redundant?(kept.last)
          next if blank?(line) && lines[i + 1] == :gap && before_gap_redundant?(lines[i + 2])

          kept << line
        end
      end

      # Whether a blank line that follows a gap is redundant, given the line kept before the gap.
      def after_gap_redundant?(previous)
        previous.nil? || blank?(previous) || previous.match?(OPENS_BLOCK)
      end

      # Whether a blank line that precedes a gap is redundant, given the line after the gap.
      def before_gap_redundant?(following)
        following.nil? || (following.is_a?(String) && (blank?(following) || following.match?(CLOSES_BLOCK)))
      end

      def blank?(line) = line.strip.empty?

      def comment?(line) = line.lstrip.start_with?("#")
    end
  end
end
