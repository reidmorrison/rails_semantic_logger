module RailsSemanticLogger
  # Writes the arguments of a job or a mail, as a log entry's payload gives them, as a JSON String,
  # so that the entry is not left out for the encoding of a String or Symbol in its arguments, nor for
  # a Float that JSON cannot represent:
  #
  # - A String that is not valid UTF-8 is made valid, keeping its text: a binary String whose bytes
  #   are UTF-8 text, such as one read with File.binread, keeps that text, and only the bytes that
  #   are not UTF-8 are replaced, such as those of an attachment. Binary data whose bytes happen to
  #   be valid UTF-8 is therefore logged as that text.
  # - A Symbol is written as its name, as JSON writes it, made valid as a String is.
  # - A Hash's keys are made safe as its values are. Keys that differ only in bytes that are replaced
  #   become the same key, and the last one's value is logged.
  # - A Float that is not finite, which JSON cannot represent, is written as a String, such as "NaN".
  # - A record that has a GlobalID is written as its GlobalID, as Active Job serializes it.
  #
  # The arguments themselves are left unchanged. The subscribers decide whether to log them, such as
  # Active Job's subscriber for a job whose class turns `log_arguments` off.
  module LoggedArguments
    # Returns [String] the arguments as JSON, on one line, so that a text log entry stays on one line.
    def self.json(arguments)
      JSON.generate(arguments.map { |argument| loggable(argument) })
    end

    # Returns the argument, or a copy of it that JSON can be generated for.
    def self.loggable(argument)
      case argument
      when String
        utf8(argument)
      when Symbol
        utf8(argument.name)
      when Hash
        argument.to_h { |key, value| [loggable(key), loggable(value)] }
      when Array
        argument.map { |value| loggable(value) }
      when Float
        argument.finite? ? argument : argument.to_s
      when GlobalID::Identification
        begin
          argument.to_global_id
        rescue StandardError
          argument
        end
      else
        argument
      end
    end

    # Returns [String] the String as valid UTF-8. A binary String is read as UTF-8, since its bytes
    # are usually UTF-8 text, and a String in another encoding is converted. A String in an encoding
    # that Ruby cannot convert to UTF-8, such as UTF-7, keeps its bytes, read as UTF-8 rather than
    # decoded, as in "x+-y" for the UTF-7 of "x+y". Bytes that are not valid either way are replaced.
    def self.utf8(string)
      utf8 =
        if string.encoding == Encoding::BINARY
          string.dup.force_encoding(Encoding::UTF_8)
        else
          begin
            string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
          rescue Encoding::ConverterNotFoundError
            string.dup.force_encoding(Encoding::UTF_8)
          end
        end
      utf8.valid_encoding? ? utf8 : utf8.scrub
    end
    private_class_method :utf8
  end
end
