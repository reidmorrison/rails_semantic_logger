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

    describe "a metric appender" do
      it "sends Semantic Logger's own metrics by default, in every context" do
        appenders.add(metric: :otlp, interval: 10)
        appenders.add_server(metric: :statsd)
        appenders.add_console(metric: :new_relic)

        assert_equal({metric: :otlp, interval: 10, internal_metrics: true}, appenders.first[0])
        assert_equal({metric: :statsd, internal_metrics: true}, appenders.server.first[0])
        assert_equal({metric: :new_relic, internal_metrics: true}, appenders.console.first[0])
      end

      it "keeps internal_metrics: false" do
        appenders.add(metric: :otlp, internal_metrics: false)

        assert_equal({metric: :otlp, internal_metrics: false}, appenders.first[0])
      end

      # It was created with its own options, which Semantic Logger refuses to add to.
      it "leaves one given as an instance as it is" do
        metric = SemanticLogger::Metric::Otlp.new
        appenders.add(metric: metric)

        assert_equal({metric: metric}, appenders.first[0])
      ensure
        metric&.close
      end

      it "creates one that sends Semantic Logger's own metrics" do
        appenders.add(metric: :otlp)
        args, = appenders.first
        metric = SemanticLogger.add_appender(**args)

        assert_predicate metric, :internal_metrics?
      ensure
        SemanticLogger.remove_appender(metric) if metric
      end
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

        assert_equal([{metric: :otlp, internal_metrics: true}, {appender: appender}, {logger: logger}],
                     appenders.server.map(&:first))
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
      # The value of each of the settings, by name.
      def values_of(settings)
        settings.to_h { |setting| [setting, options.public_send(setting)] }
      end

      it "does not warn before the logger is initialized" do
        _out, err = capture_io do
          options.appenders { |appenders| appenders.add(file_name: "log/test.log") }
        end

        refute_match(/too late|ignored/, err)
      end

      # As from config/initializers, where a late `add` would never be created, while a late `add_server`
      # would replace the default screen appender.
      it "warns when appenders are declared too late, and ignores them" do
        options.logger_initialized!
        called = false

        _out, err = capture_io do
          options.appenders do |appenders|
            called = true
            appenders.add_server(io: $stdout)
          end
        end

        assert_match(/`config.rails_semantic_logger.appenders` was set too late to take effect, so it is ignored/, err)
        assert_match(%r{config/initializers}, err)
        refute called, "the block was called"
        refute_predicate options, :appenders?
      end

      it "keeps the appenders declared in time" do
        options.appenders { |appenders| appenders.add(file_name: "log/test.log") }
        options.logger_initialized!
        capture_io { options.appenders { |appenders| appenders.add(io: $stdout) } }

        assert_equal [{file_name: "log/test.log"}], options.appenders.map(&:first)
      end

      it "does not warn when reading appenders without a block after initialization" do
        options.logger_initialized!

        _out, err = capture_io { options.appenders }

        assert_empty err
      end

      # A late `semantic = false` would leave this gem's Rack logger, which the logger's initialization
      # put in place, with Rails' text log subscribers, which the engine's later hooks would keep.
      it "warns when a logger-init setting (semantic) is set too late, and keeps its value" do
        options.logger_initialized!

        _out, err = capture_io { options.semantic = false }

        assert_match(/`config.rails_semantic_logger.semantic` was set too late to take effect, so it is ignored/, err)
        assert_match(%r{config/initializers}, err)
        assert options.semantic
      end

      it "keeps the value of every logger-init setting once the logger is initialized" do
        settings = RailsSemanticLogger::Options::LOGGER_INIT_SETTINGS
        before   = values_of(settings)
        options.logger_initialized!

        _out, err = capture_io { before.each { |setting, value| options.public_send(:"#{setting}=", !value) } }

        assert_equal before, values_of(settings)
        assert_equal settings.size, err.scan("was set too late").size
      end

      it "does not warn for a post-init setting (started) merely after logger initialization" do
        options.logger_initialized!

        _out, err = capture_io { options.started = true }

        assert_empty err
        assert options.started
      end

      it "warns when a post-init setting (started) is set once the app is fully initialized, and keeps its value" do
        options.fully_initialized!

        _out, err = capture_io { options.started = true }

        assert_match(/`config.rails_semantic_logger.started` was set too late to take effect, so it is ignored/, err)
        refute options.started
      end

      it "keeps the value of every post-init setting once the app is fully initialized" do
        settings = RailsSemanticLogger::Options::POST_INIT_SETTINGS
        before   = values_of(settings)
        options.fully_initialized!

        _out, err = capture_io { before.each { |setting, value| options.public_send(:"#{setting}=", !value) } }

        assert_equal before, values_of(settings)
        assert_equal settings.size, err.scan("was set too late").size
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
      # The dummy application's boot has called it already.
      @remembered = RailsSemanticLogger.send(:reset_server_appenders)
    end

    after do
      (SemanticLogger.appenders.to_a - @original_appenders).each { |appender| SemanticLogger.remove_appender(appender) }
      RailsSemanticLogger.send(:reset_server_appenders, @remembered)
    end

    def declare_server_appender(&block)
      declared = RailsSemanticLogger::Appenders.new
      declared.add_server(appender: SemanticLogger::Test::CaptureLogEvents.new)
      options = Rails.application.config.rails_semantic_logger
      options.stub(:appenders?, true) { options.stub(:appenders, declared, &block) }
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

    # Such as `rails server` that also starts a Delayed Job worker, which would write each entry twice.
    it "adds the declared add_server appenders once per process" do
      count = SemanticLogger.appenders.size

      declare_server_appender { 2.times { RailsSemanticLogger.add_server_appenders } }

      assert_equal count + 1, SemanticLogger.appenders.size
    end

    it "adds them again once they have been removed" do
      count = SemanticLogger.appenders.size

      declare_server_appender do
        RailsSemanticLogger.add_server_appenders
        (SemanticLogger.appenders.to_a - @original_appenders).each do |appender|
          SemanticLogger.remove_appender(appender)
        end
        RailsSemanticLogger.add_server_appenders
      end

      assert_equal count + 1, SemanticLogger.appenders.size
    end

    # Semantic Logger returns no appender for one that it ignores, such as a second stdout appender,
    # and warns each time.
    it "asks for an appender that Semantic Logger ignored once, rather than on every call" do
      calls = 0

      declare_server_appender do
        SemanticLogger.stub(:add_appender, ->(**) { (calls += 1) && nil }) do
          2.times { RailsSemanticLogger.add_server_appenders }
        end
      end

      assert_equal 1, calls
    end

    it "tries again after a call that raised before it added any" do
      declared = RailsSemanticLogger::Appenders.new
      declared.add_server(appender: :unknown)
      options = Rails.application.config.rails_semantic_logger

      options.stub(:appenders?, true) do
        options.stub(:appenders, declared) do
          2.times { assert_raises(StandardError) { RailsSemanticLogger.add_server_appenders } }
        end
      end
    end

    it "adds none of them again after a call that raised partway" do
      declared = RailsSemanticLogger::Appenders.new
      declared.add_server(appender: SemanticLogger::Test::CaptureLogEvents.new)
      declared.add_server(appender: :unknown)
      count   = SemanticLogger.appenders.size
      options = Rails.application.config.rails_semantic_logger

      options.stub(:appenders?, true) do
        options.stub(:appenders, declared) do
          assert_raises(StandardError) { RailsSemanticLogger.add_server_appenders }
          RailsSemanticLogger.add_server_appenders
        end
      end

      assert_equal count + 1, SemanticLogger.appenders.size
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
    before do
      @dir            = Dir.mktmpdir
      @original_count = SemanticLogger.appenders.size
      @calls          = []
    end

    after do
      SemanticLogger.appenders.to_a.drop(@original_count).each { |appender| SemanticLogger.remove_appender(appender) }
      FileUtils.remove_entry(@dir)
    end

    # Adds the declared appenders, recording the arguments that add_appenders gives
    # SemanticLogger.add_appender, and adds each one without its internal_logger:, so that the test
    # app's internal logger stays in place.
    def add_appenders(appenders)
      original = SemanticLogger.method(:add_appender)
      record   = lambda do |**args, &block|
        @calls << args
        original.call(**args.except(:internal_logger), &block)
      end
      SemanticLogger.stub(:add_appender, record) { RailsSemanticLogger.add_appenders(appenders) }
    end

    it "creates each declared appender and reports to the file of the first file appender" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(io: StringIO.new, formatter: :json)
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default, async: true)
      appenders.add(file_name: File.join(@dir, "other.log"), formatter: :json)

      add_appenders(appenders)

      assert_equal 3, SemanticLogger.appenders.size - @original_count
      assert_equal([nil, true, nil], @calls.map { |args| args[:internal_logger] })
    end

    it "builds the internal logger's formatter from a formatter declared as a Symbol or Hash" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: {color: {ap: {multiline: false}}})

      add_appenders(appenders)

      assert_equal([true], @calls.map { |args| args[:internal_logger] })
    end

    {
      "a block"   => [nil, ->(log, _logger) { log.message }],
      "an object" => [SemanticLogger::Formatters::Json.new, nil],
      "a Proc"    => [->(log, _logger) { log.message }, nil]
    }.each do |what, (formatter, block)|
      it "gives the internal logger the default format for #{what}, which is not shared" do
        appenders = RailsSemanticLogger::Appenders.new
        appenders.add(file_name: File.join(@dir, "custom.log"), **{formatter: formatter}.compact, &block)

        add_appenders(appenders)

        assert_equal([{formatter: :default}], @calls.map { |args| args[:internal_logger] })
      end
    end

    it "leaves the internal logger unchanged without a declared file appender" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(io: StringIO.new, formatter: :json)

      add_appenders(appenders)

      assert_equal([nil], @calls.map { |args| args[:internal_logger] })
    end

    it "keeps the internal_logger: that the application declared, on any appender" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default)
      appenders.add(io: StringIO.new, formatter: :json, internal_logger: true)

      add_appenders(appenders)

      assert_equal([nil, true], @calls.map { |args| args[:internal_logger] })
    end

    it "claims the next declared file after one declared with internal_logger: false" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default, internal_logger: false)
      appenders.add(file_name: File.join(@dir, "other.log"), formatter: :default)

      add_appenders(appenders)

      assert_equal([false, true], @calls.map { |args| args[:internal_logger] })
    end

    [false, nil].each do |append|
      it "claims the next declared file after one declared with append: #{append.inspect}" do
        appenders = RailsSemanticLogger::Appenders.new
        appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default, append: append)
        appenders.add(file_name: File.join(@dir, "other.log"), formatter: :default)

        add_appenders(appenders)

        assert_equal([nil, true], @calls.map { |args| args[:internal_logger] })
      end
    end

    it "claims a declared file with internal_logger: nil, the same as none" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default, internal_logger: nil)

      add_appenders(appenders)

      assert_equal([true], @calls.map { |args| args[:internal_logger] })
    end

    it "claims the internal logger beside an appender declared with internal_logger: nil" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(io: StringIO.new, formatter: :json, internal_logger: nil)
      appenders.add(file_name: File.join(@dir, "custom.log"), formatter: :default)

      add_appenders(appenders)

      assert_equal([nil, true], @calls.map { |args| args[:internal_logger] })
    end

    it "has Semantic Logger create the directory of a declared log file, once its directives are applied" do
      path      = File.join(@dir, "log", "custom.log")
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: path, formatter: :default)

      add_appenders(appenders)

      assert File.directory?(File.join(@dir, "log"))
      assert_equal path, SemanticLogger.appenders.to_a.last.file_name
    end

    it "creates no directory named after the directives of a declared log file" do
      appenders = RailsSemanticLogger::Appenders.new
      appenders.add(file_name: File.join(@dir, "log", "%Y", "custom.log"), formatter: :default)

      add_appenders(appenders)
      opened = File.basename(File.dirname(SemanticLogger.appenders.to_a.last.current_file_name))

      assert_equal [opened], Dir.children(File.join(@dir, "log"))
      refute_equal "%Y", opened
    end
  end
end
