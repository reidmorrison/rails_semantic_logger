# Checks the rule of CLAUDE.md that every payload field and named tag holds values of one type in every
# entry, as a store that maps fields as it first sees them, such as Elasticsearch, rejects the entries
# whose field has another. Semantic Logger's OpenTelemetry formatter writes the named tags and the
# payload as attributes of one map, so a named tag and a payload field of the same name are one field.
#
# It records the JSON type of each top-level payload field and named tag of every entry that the tests
# log, from a Semantic Logger on_log subscriber, which sees the entries that semantic_logger_events
# captures too, as they were logged, before the appenders redact them. Once the tests have run, its
# reporter fails the run when a field held more than one type, naming an entry that logged each and the
# test that logged it, or when it could not check an entry.
#
# It sees only what the tests log: a field that another adapter, or another version of a library, gives
# another type, which no test logs, is not checked. Keep to the rule when adding a field.
module FieldTypes
  # The fields that may hold more than one type, each with the types that it may hold and the reason.
  ALLOWED = {
    params: {
      types:  %w[object string],
      reason: "Action Controller logs parameters that are not a Hash as they are, which Rails never " \
              "instruments, but another library may (see LoggedParams)"
    }
  }.freeze

  # The most entries that the check could not read to keep, to name them.
  MAX_ERRORS = 10

  @types        = {}
  @errors       = []
  @current_test = nil
  @mutex        = Mutex.new

  # Fails the run when a field held more than one type, or an entry could not be checked, and names each.
  class Reporter < Minitest::AbstractReporter
    def initialize(io)
      super()
      @io = io
    end

    # Notes the test about to run, which the examples name.
    def prerecord(klass, name)
      FieldTypes.current_test = "#{klass}##{name}"
    end

    # What #report found, read without a lock, as Minitest also asks from its SIGINFO handler (Ctrl-T),
    # where a Mutex raises: true until the check is complete.
    def passed? = @passed != false

    def report
      conflicts = FieldTypes.conflicts
      errors    = FieldTypes.errors
      @passed   = conflicts.empty? && errors.empty?
      report_conflicts(conflicts) unless conflicts.empty?
      report_errors(errors) unless errors.empty?
    end

    private

    def report_conflicts(conflicts)
      @io.puts
      @io.puts "These payload fields or named tags held more than one type (see test/field_types.rb):"
      conflicts.each do |field, types|
        @io.puts "  #{field}:"
        types.each { |type, example| @io.puts "    #{type}, in the #{example}" }
      end
    end

    def report_errors(errors)
      @io.puts
      @io.puts "These entries could not be checked (see test/field_types.rb):"
      errors.each { |error| @io.puts "  #{error}" }
    end
  end

  class << self
    attr_writer :current_test

    # Records the type of each named tag and payload field of an entry: Semantic Logger calls it for
    # every entry logged (see SemanticLogger.on_log), and reports only to its internal logger what it
    # raises, so an entry that it could not check is kept, to fail the run.
    def call(log)
      record(log, log.named_tags, "named tags")
      record(log, log.payload, "payload")
    rescue StandardError => e
      @mutex.synchronize { @errors << error_text(e, log) if @errors.size < MAX_ERRORS }
    end

    # Returns [Hash{Symbol => Hash{String => String}}] each field that held more than one type, but for
    # one that held only the types that ALLOWED gives it, with an entry that logged each type.
    def conflicts
      @mutex.synchronize do
        @types.reject { |field, types| types.size == 1 || allowed?(field, types) }.transform_values(&:dup)
      end
    end

    # Returns [Array<String>] each error raised by an entry that could not be checked, and the entry.
    def errors = @mutex.synchronize { @errors.dup }

    # Adds the reporter to the run (see Minitest.register_plugin).
    def minitest_plugin_init(options)
      Minitest.reporter << Reporter.new(options[:io])
    end

    private

    def allowed?(field, types)
      allowed = ALLOWED.dig(field, :types)
      !allowed.nil? && (types.keys - allowed).empty?
    end

    # A key is a field under its text, as JSON writes it, whatever its class.
    def record(log, fields, source)
      return unless fields.is_a?(Hash)

      fields.each do |field, value|
        type = json_type(value)
        next unless type

        @mutex.synchronize do
          types = (@types[field.to_s.to_sym] ||= {})
          types[type] ||= example(log, source)
        end
      end
    end

    # Where the entry was logged: its logger, its message, and the test that was running. The message
    # is quoted with `inspect`, which escapes what another encoding, such as binary text, would not
    # let the test's name join.
    def example(log, source)
      text = "#{source} of #{log.name}: #{log.message.to_s[0, 100].inspect}"
      @current_test ? "#{text}, during #{@current_test}" : text
    end

    # The error that an entry raised, and the entry, or when that cannot be described either, the
    # error's class and the entry's logger, so that the error is always kept.
    def error_text(error, log)
      "#{error.class}: #{error.message}, for the #{example(log, 'entry')}"
    rescue StandardError
      "#{error.class}, for an entry of #{log.name}"
    end

    # Returns [String|nil] the type that JSON gives the value, as a formatter writes it: nil for nil,
    # which every type accepts. A value of another class is typed as its `as_json`, as a Time is a String.
    def json_type(value)
      case value
      when nil            then nil
      when Hash           then "object"
      when Array          then "array"
      when String, Symbol then "string"
      when Integer, Float then "number"
      when true, false    then "boolean"
      else
        json = value.as_json
        json.instance_of?(value.class) ? value.class.name : json_type(json)
      end
    end
  end
end

SemanticLogger.on_log(FieldTypes)
Minitest.register_plugin(FieldTypes)
