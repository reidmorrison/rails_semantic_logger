require_relative "test_helper"

class CreateLoggerTest < Minitest::Test
  Config = Struct.new(:rails_semantic_logger, :paths, :colorize_logging, :root)

  describe "RailsSemanticLogger.create_logger" do
    before do
      @dir            = Dir.mktmpdir
      @original_count = SemanticLogger.appenders.size
      @original_level = SemanticLogger.default_level
    end

    after do
      SemanticLogger.appenders.to_a.drop(@original_count).each { |appender| SemanticLogger.remove_appender(appender) }
      SemanticLogger.default_level = @original_level
      FileUtils.remove_entry(@dir)
    end

    # The internal logger that the engine set for the dummy application, as the tests that replace it
    # leave it.
    def restore_internal_logger
      SemanticLogger.set_internal_logger(
        file_name: RailsSemanticLogger.default_log_file_name(Rails.application.config),
        formatter: RailsSemanticLogger.default_file_formatter(
          colorize: Rails.application.config.colorize_logging != false
        )
      )
    end

    def config(log_path: File.join(@dir, "log", "default.log"), root: @dir)
      options = RailsSemanticLogger::Options.new
      yield options.appenders if block_given?
      Config.new(options, {"log" => [log_path]}, true, Pathname.new(root))
    end

    it "stops the boot when Semantic Logger refuses an option of a declared appender" do
      declared = config { |appenders| appenders.add(file_name: File.join(@dir, "app.log"), levle: :info) }

      error = assert_raises(ArgumentError) { RailsSemanticLogger.create_logger(declared) }

      assert_match(/levle/, error.message)
      assert_equal @original_count, SemanticLogger.appenders.size
      assert_equal @original_level, SemanticLogger.default_level
    end

    it "stops the boot when Semantic Logger refuses the type of an option of a declared appender" do
      declared = config { |appenders| appenders.add(file_name: File.join(@dir, "app.log"), permissions: "0640") }

      assert_raises(TypeError) { RailsSemanticLogger.create_logger(declared) }
      assert_equal @original_level, SemanticLogger.default_level
    end

    it "stops the boot when Semantic Logger refuses the internal logger's configuration" do
      declared = config do |appenders|
        appenders.add(file_name: File.join(@dir, "app.log"), internal_logger: {formatter: Object.new})
      end

      assert_raises(ArgumentError) { RailsSemanticLogger.create_logger(declared) }
      assert_equal @original_level, SemanticLogger.default_level
    end

    it "sets an internal logger that Semantic Logger accepts from a declaration with every kind of option" do
      path     = File.join(@dir, "app.log")
      declared = config do |appenders|
        appenders.add(
          file_name: path, formatter: :json, append: true, exclusive_lock: false, level: :info,
          filter: /Ping/, application: "shop", async: true, reopen_period: "1d", retry_count: 2,
          encoding: Encoding::UTF_8, permissions: 0o640
        )
      end

      RailsSemanticLogger.create_logger(declared)
      SemanticLogger.internal_logger.warn("create_logger declaration test")

      assert_includes File.read(path), "create_logger declaration test"
    ensure
      restore_internal_logger
    end

    it "writes the default log file where the application lives, even with a % in its path" do
      root = File.join(@dir, "my%20app")
      path = File.join(root, "log", "test.log")

      RailsSemanticLogger.create_logger(config(log_path: path, root: root))
      SemanticLogger.internal_logger.warn("create_logger percent test")

      assert_includes File.read(path), "create_logger percent test"
      assert_equal ["my%20app"], Dir.children(@dir)
    ensure
      restore_internal_logger
    end

    it "gives Semantic Logger the application's log file with each % of its root doubled" do
      root = "/apps/my%20app"

      assert_equal "/apps/my%%20app/log/test.log",
                   RailsSemanticLogger.default_log_file_name(config(log_path: "#{root}/log/test.log", root: root))
    end

    it "escapes the root of a relative log path, as Rails expands it, also when it leaves the root" do
      root = "/srv/my%20app/releases/1"

      assert_equal "/srv/my%%20app/releases/1/log/production.log",
                   RailsSemanticLogger.default_log_file_name(config(log_path: "log/production.log", root: root))
      assert_equal "/srv/my%%20app/shared/log/production.log",
                   RailsSemanticLogger.default_log_file_name(
                     config(log_path: "../../shared/log/production.log", root: root)
                   )
    end

    it "leaves a format directive that the application set in its log path for Semantic Logger" do
      root = "/apps/my%20app"

      assert_equal "/apps/my%%20app/log/app-%p.log",
                   RailsSemanticLogger.default_log_file_name(config(log_path: "#{root}/log/app-%p.log", root: root))
      assert_equal "/var/log/app-%p.log",
                   RailsSemanticLogger.default_log_file_name(config(log_path: "/var/log/app-%p.log", root: root))
      assert_equal "/apps/my%%20app/log/app-%p.log",
                   RailsSemanticLogger.default_log_file_name(config(log_path: "log/app-%p.log", root: root))
    end

    it "writes Semantic Logger's own problems in the default format to a declared file with a Proc formatter" do
      path     = File.join(@dir, "app.log")
      format   = ->(log, _logger) { "PROC #{log.message}" }
      declared = config { |appenders| appenders.add(file_name: path, formatter: format) }

      RailsSemanticLogger.create_logger(declared)
      SemanticLogger.internal_logger.warn("create_logger proc test")
      line = File.readlines(path).find { |entry| entry.include?("create_logger proc test") }

      refute_nil line
      assert_match(/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+ W \[/, line)
    ensure
      restore_internal_logger
    end

    it "logs to $stderr at :warn when the log file is a directory" do
      unopenable = config(log_path: @dir)

      _out, err = capture_io { RailsSemanticLogger.create_logger(unopenable) }
      SemanticLogger.flush

      assert_equal :warn, SemanticLogger.default_level
      assert_match(/Unable to access log file/, err)
      assert_match(/it is a directory/, err)
    ensure
      restore_internal_logger
    end

    it "logs to $stderr at :warn when the log file cannot be opened" do
      blocker = File.join(@dir, "not_a_directory")
      File.write(blocker, "")
      unopenable = config(log_path: File.join(blocker, "test.log"))

      _out, err = capture_io { RailsSemanticLogger.create_logger(unopenable) }
      SemanticLogger.flush

      assert_equal :warn, SemanticLogger.default_level
      assert_equal 1, SemanticLogger.appenders.size - @original_count
      assert_match(/Unable to access log file/, err)
    ensure
      restore_internal_logger
    end
  end
end
