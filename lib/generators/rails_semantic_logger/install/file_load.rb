require "ripper"

module RailsSemanticLogger
  module Generators
    # A statement of a settings file that loads another file, such as `require_relative "production"`,
    # or reads one to evaluate it, such as `eval File.read(File.expand_path("production.rb", __dir__))`.
    #
    # Knows the name of the environment whose settings file it loads, if any: a file in the directory of
    # the file that loads it, or in a directory named environments. It asks Ripper.
    class FileLoad
      # The start of a line that may load a file.
      LINE    = /\A\s*(?:require|require_relative|load|(?:[\w:]+\s*&?\.\s*)*(?:instance_|class_|module_)?eval)\b/
      METHODS = %w[require require_relative load eval instance_eval class_eval module_eval].freeze
      # What the directory of a file loaded relative to the file that loads it is, when it is beside it:
      # `require_relative "production"`, `File.expand_path("production.rb", __dir__)` or
      # `File.expand_path("../production", __FILE__)`.
      BESIDE  = %w[. ..].freeze

      # Whether the line, without its comments, may start such a statement.
      def self.line?(line) = line.match?(LINE)

      # statement: [String] the source of the statement, without its comments.
      def initialize(statement)
        @statement = statement
      end

      # Returns [String|nil] the name of the environment whose file it loads, such as "production" for
      # `require_relative "production"`, `load File.expand_path("production.rb", __dir__)`,
      # `load "#{__dir__}/production.rb"` or `require Rails.root.join("config/environments/production")`.
      # Not a file named after an environment elsewhere, such as `require "my_gem/production"`, nor a
      # String of the statement's condition, as in `require "newrelic_rpm" if ENV["APP_ENV"] == "production"`.
      # Only the first argument names the file: those after it are, for `eval`, a binding, the name of
      # the file to report and a line, as in `eval File.read(path), binding, path`.
      def environment
        method, arguments = call(Ripper.sexp(@statement))
        return unless method

        argument  = first_argument(arguments)
        location  = location?(argument)
        path      = strings(argument).join("/").squeeze("/")
        # What follows the file's own location, as in "#{__dir__}/production.rb" or
        # `File.dirname(__FILE__) + "/production"`, is relative to it.
        path      = path.delete_prefix("/") if location
        directory = File.dirname(path)
        beside    = (method == "require_relative" || location) && BESIDE.include?(directory)
        File.basename(path, ".rb") if beside || File.basename(directory) == "environments"
      end

      private

      # Returns [Array(String, Array)|nil] the name and the arguments of the first call in the tree that
      # loads or evaluates a file (METHODS).
      def call(node)
        return unless node.is_a?(Array)

        name = called(node)
        return [name, node.last] if METHODS.include?(name)

        node.each do |child|
          found = call(child)
          return found if found
        end
        nil
      end

      # The name of the method that the node calls with arguments, such as "require" for `require "x"`,
      # `require("x")` or `Rails.application.instance_eval(...)`.
      def called(node)
        method = case node[0]
                 when :command        then node[1]
                 when :command_call   then node[3]
                 when :method_add_arg then node[1][0] == :fcall ? node[1][1] : node[1][3]
                 end
        method[1] if method.is_a?(Array) && method[0] == :@ident
      end

      # The first argument in the arguments of a call, as Ripper gives them with or without parentheses.
      def first_argument(node)
        return node unless node.is_a?(Array)

        case node[0]
        when :arg_paren, :args_add_block then first_argument(node[1])
        when Array                       then node[0]
        else                                  node
        end
      end

      # The contents of the Strings in the tree, in order.
      def strings(node)
        return [] unless node.is_a?(Array)
        return [node[1]] if node[0] == :@tstring_content

        node.flat_map { |child| strings(child) }
      end

      # Whether the tree reads where the file is, `__dir__` or `__FILE__`, to load a file beside it.
      def location?(node)
        return false unless node.is_a?(Array)
        return true if %i[@ident @kw].include?(node[0]) && %w[__dir__ __FILE__].include?(node[1])

        node.any? { |child| location?(child) }
      end
    end
  end
end
