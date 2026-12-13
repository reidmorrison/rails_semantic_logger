# Checks the rule of CLAUDE.md that every payload field and named tag holds values of one type in every
# entry, as a store that maps fields as it first sees them, such as Elasticsearch, rejects the entries
# whose field has another. Semantic Logger's OpenTelemetry formatter writes the named tags and the
# payload as attributes of one map, so a named tag and a payload field of the same name are one field.
#
# It records the JSON type of each top-level payload field and named tag of every entry that the tests
# log, from a Semantic Logger on_log subscriber, which sees the entries that semantic_logger_events
# captures too, as they were logged, before the appenders redact them. Once the tests have run, its
# reporter fails the run when a field held more than one type, and names an entry that logged each.
#
# It sees only what the tests log: a field that another adapter, or another version of a library, gives
# another type, which no test logs, is not checked. Keep to the rule when adding a field.
module FieldTypes
  # The fields that may hold more than one type, each with the reason.
  ALLOWED = {
    params: "Action Controller logs parameters that are not a Hash as they are, which Rails never " \
            "instruments, but another library may (see LoggedParams)"
  }.freeze

  @types = {}
  @mutex = Mutex.new

  # Fails the run when a field held more than one type, and names each.
  class Reporter < Minitest::AbstractReporter
    def initialize(io)
      super()
      @io = io
    end

    def passed? = FieldTypes.conflicts.empty?

    def report
      conflicts = FieldTypes.conflicts
      return if conflicts.empty?

      @io.puts
      @io.puts "These payload fields or named tags held more than one type (see test/field_types.rb):"
      conflicts.each do |field, types|
        @io.puts "  #{field}:"
        types.each { |type, example| @io.puts "    #{type}, in the #{example}" }
      end
    end
  end

  class << self
    # Records the type of each named tag and payload field of an entry: Semantic Logger calls it for
    # every entry logged (see SemanticLogger.on_log).
    def call(log)
      record(log, log.named_tags, "named tags")
      record(log, log.payload, "payload")
    end

    # Returns [Hash{Symbol => Hash{String => String}}] each field, other than those ALLOWED, that held
    # more than one type, with an entry that logged each type.
    def conflicts
      @mutex.synchronize do
        @types.reject { |field, types| types.size == 1 || ALLOWED.key?(field) }.transform_values(&:dup)
      end
    end

    # Adds the reporter to the run (see Minitest.register_plugin).
    def minitest_plugin_init(options)
      Minitest.reporter << Reporter.new(options[:io])
    end

    private

    def record(log, fields, source)
      return unless fields.is_a?(Hash)

      fields.each do |field, value|
        type = json_type(value)
        next unless type

        @mutex.synchronize do
          types = (@types[field.to_sym] ||= {})
          types[type] ||= "#{source} of #{log.name}: #{log.message}"[0, 160]
        end
      end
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
