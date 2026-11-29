require_relative "test_helper"

class CreateLoggerTest < Minitest::Test
  Config = Struct.new(:rails_semantic_logger, :paths, :colorize_logging)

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
        file_name: Rails.application.config.paths["log"].first,
        formatter: RailsSemanticLogger.default_file_formatter(
          colorize: Rails.application.config.colorize_logging != false
        )
      )
    end

    def config(log_path: File.join(@dir, "default.log"))
      options = RailsSemanticLogger::Options.new
      yield options.appenders if block_given?
      Config.new(options, {"log" => [log_path]}, true)
    end

    it "stops the boot when Semantic Logger refuses an option of a declared appender" do
      declared = config { |appenders| appenders.add(file_name: File.join(@dir, "app.log"), levle: :info) }

      error = assert_raises(ArgumentError) { RailsSemanticLogger.create_logger(declared) }

      assert_match(/levle/, error.message)
      assert_equal @original_count, SemanticLogger.appenders.size
      assert_equal @original_level, SemanticLogger.default_level
    end

    it "stops the boot when Semantic Logger refuses the internal logger's configuration" do
      declared = config { |appenders| appenders.add(file_name: File.join(@dir, "app.log")) }
      refuse   = ->(**) { raise(ArgumentError, "refused") }

      SemanticLogger.stub(:set_internal_logger, refuse) do
        assert_raises(ArgumentError) { RailsSemanticLogger.create_logger(declared) }
      end

      assert_equal @original_level, SemanticLogger.default_level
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
