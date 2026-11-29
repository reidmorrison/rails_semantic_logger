require_relative "test_helper"

class AppendersTest < Minitest::Test
  describe RailsSemanticLogger::Appenders do
    let(:appenders) { RailsSemanticLogger::Appenders.new }

    it "starts empty" do
      refute_predicate appenders, :any?
    end

    it "accumulates declarations and reports any?" do
      appenders.add(file_name: "log/test.log", formatter: :json)

      assert_predicate appenders, :any?
    end

    it "yields each declaration as [args, block]" do
      block = ->(log) { "#{log.message}!" }
      appenders.add(io: $stdout, formatter: :color)
      appenders.add(file_name: "log/test.log", &block)

      collected = appenders.to_a

      assert_equal({io: $stdout, formatter: :color}, collected[0][0])
      assert_nil collected[0][1]
      assert_equal({file_name: "log/test.log"}, collected[1][0])
      assert_same block, collected[1][1]
    end

    it "is chainable" do
      result = appenders.add(io: $stdout).add(file_name: "log/test.log")

      assert_same appenders, result
      assert_equal 2, appenders.to_a.size
    end

    describe "#add_server" do
      it "keeps context declarations out of the init-time appenders" do
        appenders.add_server

        assert_empty appenders.to_a
        assert_predicate appenders, :any?
      end

      it "defaults to $stdout with the :color formatter" do
        appenders.add_server

        args, block = appenders.server.first

        assert_equal({formatter: :color, io: $stdout}, args)
        assert_nil block
      end

      it "does not add the default io when another destination is given" do
        appenders.add_server(file_name: "log/server.log", formatter: :json)

        assert_equal({formatter: :json, file_name: "log/server.log"}, appenders.server.first[0])
      end

      it "allows overriding the io, formatter, and extra options" do
        appenders.add_server(io: $stderr, formatter: :json, level: :warn)

        assert_equal({formatter: :json, io: $stderr, level: :warn}, appenders.server.first[0])
      end

      it "gives a metric appender, an appender instance, or a logger no formatter" do
        appender = SemanticLogger::Appender::IO.new($stdout)
        logger   = Logger.new($stdout)
        appenders.add_server(metric: :otlp)
        appenders.add_server(appender: appender)
        appenders.add_server(logger: logger)

        assert_equal([{metric: :otlp}, {appender: appender}, {logger: logger}], appenders.server.map(&:first))
      end

      it "gives a file the :color formatter by default" do
        appenders.add_server(file_name: "log/server.log")

        assert_equal({formatter: :color, file_name: "log/server.log"}, appenders.server.first[0])
      end

      it "is chainable and accumulates" do
        result = appenders.add_server.add_server(file_name: "log/server.log")

        assert_same appenders, result
        assert_equal 2, appenders.server.size
      end
    end

    describe "#add_console" do
      it "keeps context declarations out of the init-time appenders" do
        appenders.add_console

        assert_empty appenders.to_a
        assert_predicate appenders, :any?
      end

      it "defaults to $stderr with the :color formatter" do
        appenders.add_console

        args, block = appenders.console.first

        assert_equal({formatter: :color, io: $stderr}, args)
        assert_nil block
      end

      it "does not add the default io when another destination is given" do
        appenders.add_console(file_name: "log/console.log", formatter: :json)

        assert_equal({formatter: :json, file_name: "log/console.log"}, appenders.console.first[0])
      end

      it "is tracked separately from #add_server" do
        appenders.add_server
        appenders.add_console

        assert_equal({formatter: :color, io: $stdout}, appenders.server.first[0])
        assert_equal({formatter: :color, io: $stderr}, appenders.console.first[0])
      end
    end
  end

  describe RailsSemanticLogger::Options do
    let(:options) { RailsSemanticLogger::Options.new }

    describe "#appenders" do
      it "is empty by default" do
        refute_predicate options, :appenders?
      end

      it "collects appenders declared in the block" do
        options.appenders do |appenders|
          appenders.add(file_name: "log/test.log", formatter: :json)
          appenders.add(io: $stdout, formatter: :color)
        end

        assert_predicate options, :appenders?
        assert_equal 2, options.appenders.to_a.size
      end

      it "returns the same collection across calls" do
        first = options.appenders

        assert_same first, options.appenders
      end
    end

    describe "the default file appender" do
      it "writes log/<environment>.log in color, with single-line Amazing Print" do
        appender = SemanticLogger.appenders.find do |app|
          app.is_a?(SemanticLogger::Appender::File) && app.file_name.to_s.end_with?("log/test.log")
        end

        assert appender, "no default file appender"
        assert_kind_of SemanticLogger::Formatters::Color, appender.formatter
        assert_equal({multiline: false}, appender.formatter.instance_variable_get(:@ai_options))
      end
    end

    describe "the appender options removed in v6" do
      %i[format ap_options filter console_logger add_file_appender].each do |option|
        it "no longer accepts #{option}, naming the generator that replaces it" do
          error = assert_raises(NoMethodError) { options.public_send(:"#{option}=", nil) }

          assert_includes error.message, "bin/rails generate rails_semantic_logger:install"
          refute_respond_to options, option
        end
      end

      it "ignores them while `rails generate` runs, so that the install generator can boot the app" do
        RailsSemanticLogger::Options.stub(:generating?, true) { options.format = :json }

        refute_respond_to options, :format
      end

      it "counts `rails destroy` as a generator run, since it loads the application too" do
        require "rails/command"
        defined = Rails::Command.const_defined?(:DestroyCommand, false)
        Rails::Command.const_set(:DestroyCommand, Class.new) unless defined

        assert_predicate RailsSemanticLogger::Options, :generating?
      ensure
        Rails::Command.send(:remove_const, :DestroyCommand) unless defined
      end
    end

    describe ".default_file_formatter" do
      it "is the default log file's: single-line Amazing Print in color, or plain text" do
        assert_equal({color: {ap: {multiline: false}}}, RailsSemanticLogger.default_file_formatter)
        assert_equal :default, RailsSemanticLogger.default_file_formatter(colorize: false)
      end
    end

    describe "deprecator registration" do
      it "is registered with the application so Rails' deprecation settings govern it" do
        assert_same RailsSemanticLogger.deprecator, Rails.application.deprecators[:rails_semantic_logger]
      end

      it "registers before the environment config is read" do
        names     = Rails.application.initializers.tsort.map { |i| i.name.to_s }
        registers = names.index("rails_semantic_logger.deprecator")

        assert_operator registers, :<, names.index("load_environment_config"),
                        "the deprecator must be registered before config/environments/*.rb is read"
      end
    end

    describe "configured after the logger is initialized" do
      it "does not warn before the logger is initialized" do
        _out, err = capture_io do
          options.appenders { |appenders| appenders.add(file_name: "log/test.log") }
        end

        refute_match(/too late|no effect/, err)
      end

      it "warns when an appender is declared too late but still records it" do
        options.logger_initialized!

        _out, err = capture_io do
          options.appenders { |appenders| appenders.add(file_name: "log/test.log") }
        end

        assert_match(/no effect/, err)
        assert_match(%r{config/initializers}, err)
        assert_predicate options, :appenders?
      end

      it "does not warn when reading appenders without a block after initialization" do
        options.logger_initialized!

        _out, err = capture_io { options.appenders }

        assert_empty err
      end

      it "warns when a logger-init setting (semantic) is set after logger initialization" do
        options.logger_initialized!

        _out, err = capture_io { options.semantic = false }

        assert_match(/semantic.*no effect/m, err)
        assert_match(%r{config/initializers}, err)
        refute options.semantic
      end

      it "does not warn for a post-init setting (started) merely after logger initialization" do
        options.logger_initialized!

        _out, err = capture_io { options.started = true }

        assert_empty err
        assert options.started
      end

      it "warns for a post-init setting (started) once the app is fully initialized" do
        options.fully_initialized!

        _out, err = capture_io { options.started = true }

        assert_match(/started.*no effect/m, err)
        assert options.started
      end

      it "does not tell post-init settings to avoid config/initializers" do
        options.fully_initialized!

        _out, err = capture_io { options.rendered = true }

        refute_match(%r{`config/initializers/\*` is loaded too late}, err)
      end
    end
  end

  describe ".add_server_appenders" do
    before do
      @original_appenders = SemanticLogger.appenders.to_a
    end

    after do
      (SemanticLogger.appenders.to_a - @original_appenders).each { |appender| SemanticLogger.remove_appender(appender) }
    end

    it "adds the default stdout appender when the app declared no appenders" do
      refute_predicate SemanticLogger.appenders, :console_output?, "expected no console appender before the test"

      RailsSemanticLogger.add_server_appenders

      assert_predicate SemanticLogger.appenders, :console_output?
    end

    it "creates the declared add_server appenders when the app owns appender config" do
      declared = RailsSemanticLogger::Appenders.new
      declared.add_server(io: $stderr)

      options = Rails.application.config.rails_semantic_logger
      options.stub(:appenders?, true) do
        options.stub(:appenders, declared) do
          RailsSemanticLogger.add_server_appenders
        end
      end

      assert_predicate SemanticLogger.appenders, :console_output?
    end

    it "adds no appender when the app owns appender config but declared no add_server" do
      options = Rails.application.config.rails_semantic_logger
      options.stub(:appenders?, true) do
        RailsSemanticLogger.add_server_appenders
      end

      refute_predicate SemanticLogger.appenders, :console_output?
    end

    it "is idempotent when a console appender already exists" do
      RailsSemanticLogger.add_server_appenders
      count = SemanticLogger.appenders.size

      RailsSemanticLogger.add_server_appenders

      assert_equal count, SemanticLogger.appenders.size
    end
  end

  describe ".add_console_appenders" do
    before do
      @original_appenders = SemanticLogger.appenders.to_a
    end

    after do
      (SemanticLogger.appenders.to_a - @original_appenders).each { |appender| SemanticLogger.remove_appender(appender) }
    end

    it "creates the declared add_console appenders when the app owns appender config" do
      declared = RailsSemanticLogger::Appenders.new
      declared.add_console(io: $stderr)

      options = Rails.application.config.rails_semantic_logger
      options.stub(:appenders?, true) do
        options.stub(:appenders, declared) do
          RailsSemanticLogger.add_console_appenders
        end
      end

      assert_predicate SemanticLogger.appenders, :console_output?
    end

    it "does not create add_server appenders for the console" do
      declared = RailsSemanticLogger::Appenders.new
      declared.add_server(io: $stderr)

      options = Rails.application.config.rails_semantic_logger
      options.stub(:appenders?, true) do
        options.stub(:appenders, declared) do
          RailsSemanticLogger.add_console_appenders
        end
      end

      refute_predicate SemanticLogger.appenders, :console_output?
    end

    it "adds the default stderr appender when the app declared no appenders" do
      refute_predicate SemanticLogger.appenders, :console_output?, "expected no console appender before the test"

      RailsSemanticLogger.add_console_appenders

      assert_predicate SemanticLogger.appenders, :console_output?
    end

    it "is idempotent when a console appender already exists" do
      RailsSemanticLogger.add_console_appenders
      count = SemanticLogger.appenders.size

      RailsSemanticLogger.add_console_appenders

      assert_equal count, SemanticLogger.appenders.size
    end
  end

  describe ".add_appenders" do
    it "creates each declared appender and reports to the file of the first file appender, in its format" do
      io             = StringIO.new
      dir            = Dir.mktmpdir
      path           = File.join(dir, "custom.log")
      other_path     = File.join(dir, "other.log")
      original_count = SemanticLogger.appenders.size

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(io: io, formatter: :json)
      appenders.add(file_name: path, formatter: :default, async: true)
      appenders.add(file_name: other_path, formatter: :json)

      internal = []
      SemanticLogger.stub(:set_internal_logger, ->(**args, &block) { internal << [args, block] }) do
        RailsSemanticLogger.add_appenders(appenders)
      end

      assert_equal 3, SemanticLogger.appenders.size - original_count
      assert_equal [[{file_name: path, formatter: :default}, nil]], internal
    ensure
      SemanticLogger.appenders.to_a.drop(original_count).each { |appender| SemanticLogger.remove_appender(appender) }
      FileUtils.remove_entry(dir) if dir
    end

    it "gives the internal logger the first file's reopen and retry options, but not append" do
      dir            = Dir.mktmpdir
      path           = File.join(dir, "custom.log")
      original_count = SemanticLogger.appenders.size
      options        = {reopen_period: "1d", reopen_count: 1_000, reopen_size: 1_000_000, retry_count: 3}

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: path, formatter: :json, append: false, level: :info, **options)

      internal = []
      SemanticLogger.stub(:set_internal_logger, ->(**args, &block) { internal << [args, block] }) do
        RailsSemanticLogger.add_appenders(appenders)
      end

      assert_equal [[{file_name: path, formatter: :json, **options}, nil]], internal
    ensure
      SemanticLogger.appenders.to_a.drop(original_count).each { |appender| SemanticLogger.remove_appender(appender) }
      FileUtils.remove_entry(dir) if dir
    end

    {
      "a block"   => [nil, ->(log, _logger) { log.message }],
      "an object" => [SemanticLogger::Formatters::Json.new, nil],
      "a Proc"    => [->(log, _logger) { log.message }, nil]
    }.each do |what, (formatter, block)|
      it "gives the internal logger the default formatter for #{what}, which is not shared" do
        dir            = Dir.mktmpdir
        path           = File.join(dir, "custom.log")
        original_count = SemanticLogger.appenders.size

        appenders = RailsSemanticLogger::Appenders.new
        appenders.add(file_name: path, **{formatter: formatter}.compact, &block)

        internal = []
        SemanticLogger.stub(:set_internal_logger, ->(**args, &given) { internal << [args, given] }) do
          RailsSemanticLogger.add_appenders(appenders)
        end

        assert_equal [[{file_name: path, formatter: nil}, nil]], internal
      ensure
        SemanticLogger.appenders.to_a.drop(original_count).each { |appender| SemanticLogger.remove_appender(appender) }
        FileUtils.remove_entry(dir) if dir
      end
    end

    it "gives the internal logger a formatter declared as a Hash" do
      dir            = Dir.mktmpdir
      path           = File.join(dir, "custom.log")
      original_count = SemanticLogger.appenders.size

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: path, formatter: {color: {ap: {multiline: false}}})

      internal = []
      SemanticLogger.stub(:set_internal_logger, ->(**args) { internal << args }) do
        RailsSemanticLogger.add_appenders(appenders)
      end

      assert_equal [{file_name: path, formatter: {color: {ap: {multiline: false}}}}], internal
    ensure
      SemanticLogger.appenders.to_a.drop(original_count).each { |appender| SemanticLogger.remove_appender(appender) }
      FileUtils.remove_entry(dir) if dir
    end

    it "leaves the internal logger unchanged without a declared file appender" do
      original_count = SemanticLogger.appenders.size

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(io: StringIO.new, formatter: :json)

      internal = []
      SemanticLogger.stub(:set_internal_logger, ->(**args) { internal << args }) do
        RailsSemanticLogger.add_appenders(appenders)
      end

      assert_empty internal
    ensure
      SemanticLogger.appenders.to_a.drop(original_count).each { |appender| SemanticLogger.remove_appender(appender) }
    end

    it "has Semantic Logger create the directory of a declared log file, once its directives are applied" do
      dir  = Dir.mktmpdir
      path = File.join(dir, "log", "custom.log")

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: path, formatter: :default)

      SemanticLogger.stub(:set_internal_logger, ->(**) {}) { RailsSemanticLogger.add_appenders(appenders) }
      added = SemanticLogger.appenders.to_a.last

      assert File.directory?(File.join(dir, "log"))
      assert_equal path, added.file_name
    ensure
      SemanticLogger.remove_appender(added) if added
      FileUtils.remove_entry(dir) if dir
    end

    it "creates no directory named after the directives of a declared log file" do
      dir  = Dir.mktmpdir
      path = File.join(dir, "log", "%Y", "custom.log")

      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: path, formatter: :default)

      SemanticLogger.stub(:set_internal_logger, ->(**) {}) { RailsSemanticLogger.add_appenders(appenders) }
      added = SemanticLogger.appenders.to_a.last

      assert_equal [File.basename(File.dirname(added.current_file_name))], Dir.children(File.join(dir, "log"))
      refute_equal "%Y", File.basename(File.dirname(added.current_file_name))
    ensure
      SemanticLogger.remove_appender(added) if added
      FileUtils.remove_entry(dir) if dir
    end
  end
end
