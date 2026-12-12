require_relative "test_helper"

class RailsTest < Minitest::Test
  describe "Rails" do
    describe ".logger" do
      it "replaces the Rails logger" do
        assert_kind_of SemanticLogger::Logger, Rails.logger
      end

      it "uses the colorized formatter" do
        assert_kind_of SemanticLogger::Formatters::Color, SemanticLogger.appenders.first.formatter
      end

      it "is compatible with Rails logger" do
        assert_nil Rails.logger.formatter
        Rails.logger.formatter = "blah"

        assert_equal "blah", Rails.logger.formatter
      end
    end

    describe ".give_logger" do
      def component(logger)
        Class.new do
          class << self
            attr_accessor :logger
          end
          self.logger = logger
        end
      end

      it "gives a component that has Rails' logger its own, as it loads, and keeps another" do
        own      = SemanticLogger::Logger.new("Component")
        defaults = component(Rails.logger)
        chosen   = component(SemanticLogger::Logger.new("Chosen"))
        before   = chosen.logger

        RailsSemanticLogger.give_logger(:rails_semantic_logger_give_logger_test, own)
        ActiveSupport.run_load_hooks(:rails_semantic_logger_give_logger_test, defaults)
        ActiveSupport.run_load_hooks(:rails_semantic_logger_give_logger_test, chosen)

        assert_same own, defaults.logger
        assert_same before, chosen.logger
      end

      it "gives Action Controller and Active Job a logger of their own name" do
        assert_equal "ActionController::Base", ActionController::Base.logger.name
        assert_same ActionController::Base.logger, ActionController::API.logger
        assert_equal "ActiveJob::Base", ActiveJob::Base.logger.name
      end
    end

    describe ".record_call_sites_in_console" do
      before do
        @call_site_level = SemanticLogger.call_site_level
        @default_level   = SemanticLogger.default_level
        @starting        = RailsSemanticLogger.instance_variable_get(:@starting_call_site_level)
        SemanticLogger.default_level = :info
      end

      after do
        SemanticLogger.call_site_level = @call_site_level
        SemanticLogger.default_level   = @default_level
        RailsSemanticLogger.instance_variable_set(:@starting_call_site_level, @starting)
      end

      def start_in(env)
        SemanticLogger.call_site_level = :error
        RailsSemanticLogger.record_call_sites_in_development(ActiveSupport::EnvironmentInquirer.new(env))
      end

      it "records the call sites at the default level when the application kept the starting level" do
        start_in("production")
        RailsSemanticLogger.record_call_sites_in_console

        assert_equal :info, SemanticLogger.call_site_level
      end

      it "keeps the call sites turned off by the application" do
        start_in("production")
        SemanticLogger.call_site_level = nil
        RailsSemanticLogger.record_call_sites_in_console

        assert_nil SemanticLogger.call_site_level
      end

      it "keeps the level that the application chose" do
        start_in("production")
        SemanticLogger.call_site_level = :warn
        RailsSemanticLogger.record_call_sites_in_console

        assert_equal :warn, SemanticLogger.call_site_level
      end

      it "keeps a starting level that already records them, as in development" do
        start_in("development")
        RailsSemanticLogger.record_call_sites_in_console

        assert_equal :trace, SemanticLogger.call_site_level
      end
    end

    describe "ActiveSupport::Cache::Store.logger" do
      it "logs each cache operation at :trace, so not at :debug" do
        logger = ActiveSupport::Cache::Store.logger
        store  = ActiveSupport::Cache::MemoryStore.new
        quiet  = logger.with_level(:debug) { semantic_logger_events { store.read("key") } }
        traced = logger.with_level(:trace) { semantic_logger_events { store.read("key") } }
        cache  = ->(logs) { logs.select { |log| log.name == "ActiveSupport::Cache::Store" } }

        assert_kind_of SemanticLogger::DebugAsTraceLogger, logger
        assert_empty cache.call(quiet)
        assert_equal [:trace], cache.call(traced).map(&:level)
        assert_match(/\ACache read: key/, cache.call(traced).first.message)
      end
    end

    describe "SemanticLogger.backtrace_cleaner" do
      let(:app_frame) { "#{Rails.root}/app/controllers/articles_controller.rb:5:in 'ArticlesController#show'" }
      let(:gem_frame) { "#{Gem.path.first}/gems/actionpack-8.1.4/lib/action_controller/metal.rb:9:in 'dispatch'" }

      it "keeps the application's frames, with the application's backtrace cleaner" do
        assert_kind_of RailsSemanticLogger::BacktraceCleaner, SemanticLogger.backtrace_cleaner
        assert_equal Rails.backtrace_cleaner.clean([app_frame, gem_frame]),
                     SemanticLogger.backtrace_cleaner.clean([app_frame, gem_frame])
      end

      it "keeps the framework's frames, shortened, when the application has none, as Rails' log does" do
        skip "BACKTRACE turns off Rails' backtrace filters" if ENV["BACKTRACE"]

        assert_equal ["actionpack (8.1.4) lib/action_controller/metal.rb:9:in 'dispatch'"],
                     SemanticLogger.backtrace_cleaner.clean([gem_frame])
      end
    end

    describe "SemanticLogger.internal_logger" do
      it "writes Semantic Logger's own problems to the default log file, at :warn and above" do
        path     = Rails.application.config.paths["log"].first
        marker   = "internal logger test #{SecureRandom.hex(8)}"
        internal = SemanticLogger.internal_logger

        internal.info("#{marker} info")
        internal.warn("#{marker} warn")
        lines = File.readlines(path).select { |line| line.include?(marker) }

        assert_equal 1, lines.size
        assert_includes lines.first, "#{marker} warn"
        assert_includes lines.first, "SemanticLogger"
      end
    end

    # Rails' own :initialize_logger wraps every Rails.logger in an
    # ActiveSupport::BroadcastLogger (railties application/bootstrap.rb). BroadcastLogger
    # has no #tagged of its own, so the call falls through to its #method_missing, which
    # forwards to each broadcast target in turn and therefore runs the supplied block once
    # per target. See https://github.com/rails/rails/issues/49745: the block runs N times,
    # which inside a request makes the Rack logger return N responses and raises a
    # TypeError in ActionDispatch::RequestId.
    #
    # This gem is immune by construction rather than by a workaround: the engine deletes
    # :initialize_logger and assigns a plain SemanticLogger::Logger, which multiplexes to
    # its appenders from a single object, so a tagged block is always yielded once. These
    # tests exist so that a change in either half of that arrangement fails here instead of
    # in an application.
    describe "broadcast logging" do
      it "is not wrapped in a BroadcastLogger" do
        refute_kind_of ActiveSupport::BroadcastLogger, Rails.logger
      end

      it "assigns the same logger to config.logger" do
        assert_same Rails.logger, Rails.application.config.logger
      end

      # Rails calls Rails.logger.broadcast_to from `rails server` (log_to_stdout) and from
      # the ActiveRecord console hook, both guarded by this predicate. SemanticLogger has
      # no #broadcast_to, so the override in extensions/active_support/logger.rb reports
      # that the console is already covered and leaves both branches unused.
      it "reports that the logger already outputs to the console" do
        assert ActiveSupport::Logger.logger_outputs_to?(Rails.logger, $stdout, $stderr),
               "Rails would otherwise call Rails.logger.broadcast_to, which SemanticLogger does not implement"
      end

      describe "with several appenders" do
        before do
          @original_appenders = SemanticLogger.appenders.to_a
        end

        after do
          (SemanticLogger.appenders.to_a - @original_appenders).each do |appender|
            SemanticLogger.remove_appender(appender)
          end
        end

        it "yields a tagged block once and tags every appender" do
          first  = StringIO.new
          second = StringIO.new
          SemanticLogger.add_appender(io: first, formatter: :default)
          SemanticLogger.add_appender(io: second, formatter: :default)

          runs = 0
          Rails.logger.tagged("TEST") do
            runs += 1
            Rails.logger.error("Doing something")
          end
          SemanticLogger.flush

          assert_equal 1, runs, "the tagged block must run once, not once per appender"
          [first, second].each do |io|
            assert_includes io.string, "TEST"
            assert_equal 1, io.string.scan("Doing something").size
          end
        end
      end
    end
  end
end
