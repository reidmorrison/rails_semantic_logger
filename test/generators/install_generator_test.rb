require_relative "../test_helper"
require "ripper"
require "generators/rails_semantic_logger/install/install_generator"

class InstallGeneratorTest < Rails::Generators::TestCase
  tests RailsSemanticLogger::Generators::InstallGenerator
  destination File.expand_path("../../tmp/generators", __dir__)

  APPLICATION = <<~RUBY.freeze
    module Shop
      class Application < Rails::Application
        config.load_defaults 8.1
      end
    end
  RUBY

  # As Rails 8.1 writes it.
  PRODUCTION = <<~RUBY.freeze
    Rails.application.configure do
      # Settings specified here will take precedence over those in config/application.rb.

      config.eager_load = true

      # Log to STDOUT with the current request id as a default log tag.
      config.log_tags = [ :request_id ]
      config.logger   = ActiveSupport::TaggedLogging.logger(STDOUT)

      # Change to "debug" to log everything (including potentially personally-identifiable information!).
      config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")
    end
  RUBY

  # As Rails 7.2 writes it.
  PRODUCTION_7_2 = <<~RUBY.freeze
    Rails.application.configure do
      config.eager_load = true

      # Log to STDOUT by default
      config.logger = ActiveSupport::Logger.new(STDOUT)
        .tap  { |logger| logger.formatter = ::Logger::Formatter.new }
        .then { |logger| ActiveSupport::TaggedLogging.new(logger) }

      # Prepend all log lines with the following tags.
      config.log_tags = [ :request_id ]
    end
  RUBY

  # As Rails 6 and 7.0 write it.
  PRODUCTION_7_0 = <<~RUBY.freeze
    Rails.application.configure do
      config.eager_load = true

      # Use default logging formatter so that PID and timestamp are not suppressed.
      config.log_formatter = ::Logger::Formatter.new

      # Use a different logger for distributed setups.
      # require "syslog/logger"
      # config.logger = ActiveSupport::TaggedLogging.new(Syslog::Logger.new 'app-name')

      if ENV["RAILS_LOG_TO_STDOUT"].present?
        logger           = ActiveSupport::Logger.new(STDOUT)
        logger.formatter = config.log_formatter
        config.logger    = ActiveSupport::TaggedLogging.new(logger)
      end

      config.active_record.dump_schema_after_migration = false
    end
  RUBY

  ENVIRONMENT = <<~RUBY.freeze
    Rails.application.configure do
      # Settings specified here will take precedence over those in config/application.rb.

      config.enable_reloading = true
    end
  RUBY

  setup do
    prepare_destination
    write("config/application.rb", APPLICATION)
    write("config/environments/development.rb", ENVIRONMENT)
    write("config/environments/test.rb", ENVIRONMENT)
    write("config/environments/production.rb", PRODUCTION)
  end

  # Leaves no application behind in tmp/.
  teardown { FileUtils.rm_rf(destination_root) }

  test "removes config.logger, keeps the log tags and level, and rewords Rails' comment" do
    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.logger"
      assert_includes config, "# Tag every log entry with the current request id.\n  config.log_tags = [ :request_id ]"
      assert_includes config, 'config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")'
      assert_valid_ruby config
    end
  end

  test "lists in each environment the appenders that Rails Semantic Logger created by default" do
    write("config/environments/production.rb", ENVIRONMENT)

    run_generator

    %w[development test production].each do |environment|
      assert_file "config/environments/#{environment}.rb" do |config|
        assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
        assert_includes config,
                        "    appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config), " \
                        "formatter: {color: {ap: {multiline: false}}})\n"
        assert_includes config, "    appenders.add_server(io: $stdout, formatter: :color)\n"
        assert_includes config, "    appenders.add_console(io: $stderr, formatter: :color)\n"
        assert_valid_ruby config
      end
    end
  end

  # Where Rails 7.1 and later write in production, for a platform such as Kamal or Docker to read.
  test "logs to standard output in place of the log file and the screen where config.logger wrote there" do
    file   = "appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config), "
    stdout = "    # Standard output, where the environment's Rails logger wrote\n    " \
             "appenders.add(io: $stdout, formatter: :default)\n"
    {
      "Rails 8.1"            => PRODUCTION,
      "Rails 7.2"            => PRODUCTION_7_2,
      "Logger.new"           => ENVIRONMENT.sub("config.enable_reloading = true", "config.logger = Logger.new $stdout"),
      "a kept config.logger" => ENVIRONMENT.sub("config.enable_reloading = true",
                                                "config.logger = Logger.new(STDOUT)\n  " \
                                                "config.logger.level = :debug if ENV[\"DEBUG\"]")
    }.each do |name, production|
      write("config/environments/production.rb", production)

      run_generator

      assert_file "config/environments/production.rb" do |config|
        assert_includes config, "    # #{file}", name
        assert_includes config, stdout, name
        assert_includes config, "    # appenders.add_server(io: $stdout, formatter: :color)\n", name
        assert_includes config, "    # appenders.add_console(io: $stderr, formatter: :color)\n", name
        assert_includes config, "#   appenders.add(io: $stdout, formatter: :json)", name
      end
      assert_file "config/environments/test.rb" do |config|
        refute_includes config, "# Standard output", name
        assert_includes config, "    #{file}", name
      end
    end
  end

  test "declares standard output alone where config.logger wrote there" do
    run_generator

    declared = declared_appenders(read("config/environments/production.rb"))

    assert_equal [[{io: $stdout, formatter: :default}], [], []],
                 [declared.map(&:first), declared.server.map(&:first), declared.console.map(&:first)]
  end

  test "logs to standard output with the format that the environment set" do
    production = PRODUCTION.sub("config.eager_load = true",
                                "config.eager_load = true\n  config.rails_semantic_logger.format = :json")
    write("config/environments/production.rb", production)

    run_generator

    assert_file "config/environments/production.rb", /^    appenders\.add\(io: \$stdout, formatter: :json\)$/
  end

  test "adds no standard output beside an appender that already writes to the screen" do
    production = PRODUCTION.sub("config.eager_load = true",
                                "config.eager_load = true\n  " \
                                "config.semantic_logger.add_appender(io: $stdout, formatter: :json)")
    write("config/environments/production.rb", production)

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_equal 1, config.scan(/^    appenders\.add\(io: \$stdout/).size
      refute_includes config, "# Standard output"
    end
  end

  # The block of Rails 6 and 7.0 logged to stdout only while the variable was set.
  test "keeps the log file where config.logger wrote to stdout only while RAILS_LOG_TO_STDOUT was set" do
    write("config/environments/production.rb", PRODUCTION_7_0)

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config), "
      refute_includes config, "# Standard output"
    end
    assert_includes output, "remove  config/environments/production.rb: if ENV[\"RAILS_LOG_TO_STDOUT\"].present? " \
                            "(it logged to stdout while RAILS_LOG_TO_STDOUT was set: to log to stdout, declare " \
                            "appenders.add(io: $stdout, formatter: :default) in config.rails_semantic_logger.appenders)"
  end

  test "puts the appenders after the comment that Rails writes first" do
    run_generator

    assert_file "config/environments/development.rb",
                /configure do\n  # Settings specified here.*\n\n  # Where the logs go\./
  end

  test "lists the usual alternatives, commented out, in a deployed environment only" do
    write("config/environments/staging.rb", ENVIRONMENT)

    run_generator

    %w[production staging].each do |environment|
      assert_file "config/environments/#{environment}.rb" do |config|
        assert_includes config, "#   appenders.add(io: $stdout, formatter: :json)"
        assert_includes config, "#   appenders.add(appender: :otlp)"
        assert_includes config, "#   appenders.add(metric: :otlp)"
      end
    end
  end

  test "points development, only, to the observability generator, and lists no alternatives there" do
    run_generator

    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "formatter: :json"
      assert_includes config, "#   bin/rails generate rails_semantic_logger:observability"
    end
    assert_file "config/environments/test.rb" do |config|
      refute_includes config, "formatter: :json"
      refute_includes config, "observability"
    end
  end

  test "removes the multi-line config.logger of Rails 7.2, and its comment" do
    write("config/environments/production.rb", PRODUCTION_7_2)

    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.logger"
      refute_includes config, ".tap"
      refute_includes config, "Log to STDOUT by default"
      assert_includes config, "# Prepend all log lines with the following tags.\n  config.log_tags = [ :request_id ]"
      assert_valid_ruby config
    end
  end

  test "removes the log formatter, the RAILS_LOG_TO_STDOUT block and the Syslog example of Rails 7.0" do
    write("config/environments/production.rb", PRODUCTION_7_0)

    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "log_formatter"
      refute_includes config, "RAILS_LOG_TO_STDOUT"
      refute_includes config, "Syslog"
      refute_includes config, "PID and timestamp"
      refute_includes config, "distributed setups"
      assert_includes config, "config.active_record.dump_schema_after_migration = false"
      refute_match(/\n\n\n/, config)
      assert_valid_ruby config
    end
  end

  test "carries the deprecated options into the appenders, as the engine applies them, and removes them" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.ap_options = {multiline: true} # one line per field
          config.rails_semantic_logger.filter = /Healthcheck/
          config.load_defaults 8.1
        end
      end
    RUBY
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.format = :json
        config.rails_semantic_logger.console_logger = false
      end
    RUBY

    run_generator

    assert_file "config/application.rb" do |config|
      refute_includes config, "rails_semantic_logger"
      assert_match(/class Application < Rails::Application\n    config.load_defaults/, config)
    end
    development = "appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config), " \
                  "formatter: {color: {ap: {multiline: true}}}, " \
                  "filter: /Healthcheck/)"

    assert_file "config/environments/development.rb", Regexp.new(Regexp.escape(development))
    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config), " \
                              "formatter: :json, filter: /Healthcheck/)\n"
      assert_includes config, "    # appenders.add_server(io: $stdout, formatter: :color)\n"
      assert_includes config, "    # appenders.add_console(io: $stderr, formatter: :color)\n"
      refute_includes config, "config.rails_semantic_logger.format"
    end
  end

  test "comments out the log file when add_file_appender was false" do
    write("config/environments/test.rb", ENVIRONMENT.sub("config.enable_reloading = true",
                                                         "config.rails_semantic_logger.add_file_appender = false"))

    run_generator

    assert_file "config/environments/test.rb",
                %r{    # appenders\.add\(file_name: RailsSemanticLogger\.default_log_file_name\(config\)}
  end

  test "writes the log file as plain text when colorized logging is off" do
    write("config/environments/development.rb", ENVIRONMENT.sub("config.enable_reloading = true",
                                                                "config.colorize_logging = false"))

    run_generator

    assert_file "config/environments/development.rb",
                /appenders\.add\(file_name: RailsSemanticLogger\.default_log_file_name\(config\), formatter: :default\)/
  end

  test "writes the log file in color when an environment turns colorized logging back on" do
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1",
                                                   "config.load_defaults 8.1\n    config.colorize_logging = false"))
    write("config/environments/development.rb", ENVIRONMENT.sub("config.enable_reloading = true",
                                                                "config.colorize_logging = true"))

    run_generator

    assert_file "config/environments/development.rb", /formatter: \{color: \{ap: \{multiline: false\}\}\}/
    assert_file "config/environments/test.rb", /default_log_file_name\(config\), formatter: :default\)/
  end

  test "leaves alone an environment that declares its own appenders" do
    declared = ENVIRONMENT.sub("config.enable_reloading = true",
                               "config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout) }")
    write("config/environments/development.rb", declared)

    run_generator

    assert_file "config/environments/development.rb", declared
    assert_file "config/environments/test.rb", /config\.rails_semantic_logger\.appenders do/
  end

  test "writes no environment's appenders when config/application.rb declares them" do
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1",
                                                   "config.rails_semantic_logger.appenders { |a| a.add(io: $stdout) }"))

    run_generator

    %w[development test production].each do |environment|
      assert_file "config/environments/#{environment}.rb" do |config|
        refute_includes config, "config.rails_semantic_logger.appenders do"
      end
    end
    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.logger"
    end
  end

  # The engine ignored the deprecated appender options once appenders were declared, and v6 refuses them.
  test "removes the deprecated options of an environment that declares its appenders, as they had no effect" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout) }
        config.rails_semantic_logger.add_file_appender = false
        config.rails_semantic_logger.ap_options = {multiline: true} if ENV["MULTILINE"]
        if ENV["JSON"]
          config.rails_semantic_logger.format = :json
        end
      end
    RUBY

    output = run_generator
    path   = "config/environments/production.rb"

    assert_file path do |config|
      refute_includes config, "add_file_appender"
      refute_includes config, "ap_options"
      assert_includes config, "    config.rails_semantic_logger.format = :json\n"
    end
    assert_includes output, "remove  #{path}: config.rails_semantic_logger.add_file_appender = false " \
                            "(it had no effect, since appenders are declared)"
    assert_includes output, "remove  #{path}: config.rails_semantic_logger.ap_options = {multiline: true} if " \
                            "ENV[\"MULTILINE\"] (it had no effect, since appenders are declared)"
    assert_includes output, "#{path}: left in place, remove it: v6 removed this option, which had no effect since " \
                            "appenders are declared: config.rails_semantic_logger.format = :json"
  end

  test "removes the deprecated options of every file when config/application.rb declares the appenders" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout) }
          config.rails_semantic_logger.format = :json
        end
      end
    RUBY
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.console_logger = false
        config.semantic_logger.add_appender(file_name: "log/extra.log")
      end
    RUBY

    output = run_generator

    assert_file "config/application.rb" do |config|
      refute_includes config, "format"
    end
    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "console_logger"
      assert_includes config, "config.semantic_logger.add_appender(file_name: \"log/extra.log\")"
    end
    assert_includes output, "remove  config/application.rb: config.rails_semantic_logger.format = :json " \
                            "(it had no effect, since appenders are declared)"
    assert_includes output, "remove  config/environments/production.rb: config.rails_semantic_logger.console_logger " \
                            "= false (it had no effect, since appenders are declared)"
  end

  test "leaves the deprecated options while the appenders are declared only under a condition" do
    application = <<~RUBY
      module Shop
        class Application < Rails::Application
          if ENV["JSON_LOGS"]
            config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout, formatter: :json) }
          end
          config.rails_semantic_logger.format = :json
        end
      end
    RUBY
    write("config/application.rb", application)

    output = run_generator

    assert_file "config/application.rb", application
    assert_includes output, "config/application.rb: left in place, move it into " \
                            "config.rails_semantic_logger.appenders, as v6 removed this option: " \
                            "config.rails_semantic_logger.format = :json"
  end

  test "leaves the deprecated options of an environment that loads another, even when it declares its appenders" do
    staging = <<~RUBY
      require_relative "production"

      Rails.application.configure do
        config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout) }
        config.rails_semantic_logger.format = :json
      end
    RUBY
    write("config/environments/staging.rb", staging)

    output = run_generator

    assert_file "config/environments/staging.rb", staging
    assert_includes output, "staging.rb: left in place, move it into config.rails_semantic_logger.appenders"
  end

  test "changes nothing when run again" do
    run_generator
    before = %w[development test production].to_h do |environment|
      [environment, read("config/environments/#{environment}.rb")]
    end

    run_generator

    before.each { |environment, config| assert_file "config/environments/#{environment}.rb", config }
  end

  test "leaves a RAILS_LOG_TO_STDOUT block that does more than set the Rails logger, and reports it" do
    container = <<~RUBY
      Rails.application.configure do
        if ENV["RAILS_LOG_TO_STDOUT"].present?
          $stdout.sync = true
          config.rails_semantic_logger.add_file_appender = false
          config.semantic_logger.add_appender(io: $stdout, formatter: :json)
        end
      end
    RUBY
    write("config/environments/production.rb", container)

    output = run_generator

    assert_includes output, "production.rb: left in place, declare where it sends the logs in " \
                            "config.rails_semantic_logger.appenders, and remove the logger settings inside it: " \
                            "if ENV[\"RAILS_LOG_TO_STDOUT\"].present?"
    assert_includes output, "config/environments/production.rb: left unchanged: an appenders block would override"
    assert_file "config/environments/production.rb", container
  end

  test "leaves without a word a RAILS_LOG_TO_STDOUT block that holds no setting that it removes" do
    application = <<~RUBY
      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
          if ENV["RAILS_LOG_TO_STDOUT"].present?
            config.rails_semantic_logger.appenders do |appenders|
              appenders.add(io: $stdout, formatter: :json)
            end
          end
        end
      end
    RUBY
    write("config/application.rb", application)

    output = run_generator

    assert_file "config/application.rb", application
    refute_includes output, "left in place"
    assert_includes output, "production.rb: its appenders are declared in config/application.rb"
  end

  test "leaves a setting that has a condition of its own, or is inside one" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.format = :json if ENV["JSON"]
        if ENV["SYSLOG"]
          config.logger = Syslog::Logger.new("shop")
        end
      end
    RUBY

    output = run_generator

    # An appenders block would turn off the deprecated option that stays, so the file is left unchanged.
    assert_includes output, "config/environments/production.rb: left unchanged"
    assert_file "config/environments/production.rb" do |config|
      assert_includes config, 'config.rails_semantic_logger.format = :json if ENV["JSON"]'
      assert_includes config, 'config.logger = Syslog::Logger.new("shop")'
      refute_includes config, "config.rails_semantic_logger.appenders"
    end
  end

  test "lists the appenders that the application added, and leaves out the screen when one writes to it" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.add_file_appender = false
        config.semantic_logger.add_appender(io: $stdout, formatter: :json) # for the containers
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.semantic_logger.add_appender"
      assert_includes config, "    # appenders.add(file_name: RailsSemanticLogger.default_log_file_name(config)"
      assert_includes config, "    appenders.add(io: $stdout, formatter: :json)\n"
      assert_includes config, "    # appenders.add_server(io: $stdout, formatter: :color)\n"
      assert_valid_ruby config
    end
  end

  test "keeps the appenders that config/application.rb adds when an environment declares its own" do
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1",
                                                   "config.semantic_logger.add_appender(io: $stdout)"))
    declared = "config.rails_semantic_logger.appenders { |a| a.add(io: $stderr) }"
    write("config/environments/test.rb", ENVIRONMENT.sub("config.enable_reloading = true", declared))

    run_generator

    assert_file "config/application.rb", /config\.semantic_logger\.add_appender\(io: \$stdout\)/
  end

  test "adds the appenders to a CRLF file, and after MyApp::Application.configure" do
    write("config/environments/production.rb", <<~RUBY.gsub("\n", "\r\n"))
      Shop::Application.configure do
        config.eager_load = true
        config.logger = ActiveSupport::Logger.new(STDOUT)
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "Shop::Application.configure do\r\n  # Where the logs go."
      refute_includes config, "config.logger"
      refute_match(/[^\r]\n/, config)
      assert_valid_ruby config
    end
  end

  test "changes nothing in a file without a configure block, and says that it is not taken as an environment" do
    unusual = "config = Rails.application.config\nconfig.rails_semantic_logger.format = :json\n"
    write("config/environments/production.rb", unusual)

    output = run_generator

    assert_file "config/environments/production.rb", unusual
    assert_includes output, "skip  config/environments/production.rb: it has no `.configure do` block and loads no " \
                            "environment, so it is not taken as one"
  end

  test "reports the options that an environment which cannot take its block must carry into its appenders" do
    settings = %(config.paths["log"] = "/var/log/shop.log"\n  config.rails_semantic_logger.format = :json)
    blocked  = ENVIRONMENT.sub("config.enable_reloading = true", settings)
    write("config/environments/production.rb", blocked)

    output = run_generator

    assert_file "config/environments/production.rb", blocked
    assert_includes output, "production.rb: carry these into its appenders: rails_semantic_logger.format"
  end

  test "leaves the rest of the file alone, its heredocs and commented-out settings included" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        BANNER = <<~TEXT
          a


          b
        TEXT

        # Use a different cache store in production.
        # config.cache_store = :mem_cache_store
        config.logger ||= ActiveSupport::Logger.new(STDOUT)
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    a\n\n\n    b\n"
      assert_includes config,
                      "  # Use a different cache store in production.\n  # config.cache_store = :mem_cache_store\n"
      refute_includes config, "config.logger"
      assert_valid_ruby config
    end
  end

  test "keeps the appenders of config/application.rb when an environment cannot take its block" do
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1",
                                                   "config.semantic_logger.add_appender(appender: :syslog)"))
    unusual = ENVIRONMENT.sub("config.enable_reloading = true", 'config.paths["log"] = "/var/log/staging.log"')
    write("config/environments/staging.rb", unusual)

    output = run_generator

    assert_file "config/application.rb", /config\.semantic_logger\.add_appender\(appender: :syslog\)/
    assert_file "config/environments/staging.rb", unusual
    assert_includes output, "config/environments/staging.rb: left unchanged"
    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "\n    appenders.add(appender: :syslog)"
    end
  end

  test "leaves out the screen when config/application.rb keeps an appender that writes to it" do
    added = "config.semantic_logger.add_appender(io: $stdout, formatter: :json)"
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1", added))
    declared = "config.rails_semantic_logger.appenders { |a| a.add(io: $stderr) }"
    write("config/environments/test.rb", ENVIRONMENT.sub("config.enable_reloading = true", declared))

    run_generator

    assert_file "config/application.rb", /add_appender\(io: \$stdout, formatter: :json\)/
    assert_file "config/environments/development.rb", /    # appenders\.add_server\(io: \$stdout, formatter: :color\)\n/
  end

  test "adds the block after Rails' first comment when no blank line follows it" do
    write("config/environments/development.rb",
          "Rails.application.configure do\n  # Settings specified here will take precedence.\n  config.x = 1\nend\n")

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "  # Settings specified here will take precedence.\n\n  # Where the logs go."
      assert_includes config, "  end\n\n  config.x = 1\nend\n"
      assert_valid_ruby config
    end
  end

  test "leaves an added appender that names a local variable, which the block could not see" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        log_path = Rails.root.join("log/app.json")
        config.semantic_logger.add_appender(file_name: log_path, formatter: :json)
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "config.semantic_logger.add_appender(file_name: log_path, formatter: :json)"
      refute_includes config, "appenders.add(file_name: log_path"
    end
  end

  test "leaves a setting inside a condition even when every setting of the file is in one" do
    write("config/environments/staging.rb", <<~RUBY)
      Rails.application.configure do
        if ENV["JSON"]
          config.rails_semantic_logger.format = :json
        end
      end
    RUBY

    run_generator

    assert_file "config/environments/staging.rb" do |config|
      assert_includes config, "    config.rails_semantic_logger.format = :json\n"
      refute_includes config, "config.rails_semantic_logger.appenders"
    end
  end

  test "writes a CRLF file with CRLF line endings only" do
    write("config/environments/production.rb", <<~RUBY.gsub("\n", "\r\n"))
      Rails.application.configure do
        config.semantic_logger.add_appender(
          io: $stdout, formatter: :json
        )
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "\r\r"
      refute_match(/[^\r]\n/, config)
      assert_valid_ruby config
    end
  end

  test "adds the appenders to the application's configure block, not to another library's" do
    write("config/environments/production.rb",
          "Bullet.configure do\n  enable!\nend\n\nRails.application.configure do\n  config.eager_load = true\nend\n")

    run_generator

    assert_file "config/environments/production.rb",
                /Bullet\.configure do\n  enable!\nend\n\nRails\.application\.configure do\n  # Where the logs go/
  end

  test "leaves an added appender that calls a method of the application's own, or reads config" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.semantic_logger.add_appender(file_name: log_file("app"), formatter: :json)
        config.semantic_logger.add_appender(io: $stderr, level: config.log_level)
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, 'config.semantic_logger.add_appender(file_name: log_file("app"), formatter: :json)'
      assert_includes config, "config.semantic_logger.add_appender(io: $stderr, level: config.log_level)"
    end
  end

  test "sees a screen appender written over several lines in config/application.rb" do
    added = "config.semantic_logger.add_appender(\n      io: $stdout,\n      formatter: :json\n    )"
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1", added))
    declared = "config.rails_semantic_logger.appenders { |a| a.add(io: $stderr) }"
    write("config/environments/test.rb", ENVIRONMENT.sub("config.enable_reloading = true", declared))

    run_generator

    assert_file "config/environments/development.rb", /    # appenders\.add_server\(io: \$stdout, formatter: :color\)\n/
  end

  test "leaves unchanged an environment whose screen appender has a condition" do
    conditional = 'config.semantic_logger.add_appender(io: $stdout, formatter: :json) if ENV["JSON"]'
    development = ENVIRONMENT.sub("config.enable_reloading = true", conditional)
    write("config/environments/development.rb", development)

    output = run_generator

    # The block's screen lines would print every entry a second time whenever JSON is set.
    assert_includes output, "config/environments/development.rb: left unchanged"
    assert_file "config/environments/development.rb", development
  end

  test "leaves alone the appenders of an environment that loads another one" do
    staging = <<~RUBY
      require_relative "production"

      Rails.application.configure do
        config.semantic_logger.add_appender(appender: :syslog)
        config.rails_semantic_logger.format = :json
      end
    RUBY
    write("config/environments/staging.rb", staging)

    run_generator

    assert_file "config/environments/staging.rb", staging
  end

  test "leaves unchanged an environment that another one loads and keeps its own appender settings" do
    staging = <<~RUBY
      require_relative "production"

      Rails.application.configure do
        config.rails_semantic_logger.format = :json
      end
    RUBY
    write("config/environments/staging.rb", staging)
    production = File.read(File.join(destination_root, "config/environments/production.rb"))

    output = run_generator

    assert_includes output, "config/environments/production.rb: left unchanged: config/environments/staging.rb loads it"
    assert_file "config/environments/production.rb", production
    assert_file "config/environments/staging.rb", staging
  end

  test "leaves unchanged an environment whose screen appender over several lines has a condition" do
    conditional = "config.semantic_logger.add_appender(\n    io: $stdout, formatter: :json\n  ) if ENV[\"JSON\"]"
    development = ENVIRONMENT.sub("config.enable_reloading = true", conditional)
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "config/environments/development.rb: left unchanged"
    assert_file "config/environments/development.rb", development
  end

  test "moves an appender whose filter is a lambda with a keyword parameter, or the implicit one" do
    added = "config.semantic_logger.add_appender(appender: :syslog, filter: ->(log:) { log.level == :error })\n  " \
            "config.semantic_logger.add_appender(appender: :bugsnag, filter: proc { it.level == :error })"
    write("config/environments/production.rb", ENVIRONMENT.sub("config.enable_reloading = true", added))

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    appenders.add(appender: :syslog, filter: ->(log:) { log.level == :error })\n"
      assert_includes config, "    appenders.add(appender: :bugsnag, filter: proc { it.level == :error })\n"
      refute_includes config, "config.semantic_logger.add_appender"
    end
  end

  {
    "declares its own appenders" =>
      "config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout, formatter: :json) }",
    "turns colorized logging off" => "config.colorize_logging = false"
  }.each do |what, setting|
    test "leaves unchanged an environment that another one loads and #{what}" do
      staging = %(require_relative "production"\n\nRails.application.configure do\n  #{setting}\nend\n)
      write("config/environments/staging.rb", staging)
      production = File.read(File.join(destination_root, "config/environments/production.rb"))

      run_generator

      assert_file "config/environments/production.rb", production
      assert_file "config/environments/development.rb", /config\.rails_semantic_logger\.appenders do/
    end
  end

  {
    "a local variable beside a block parameter of the same name" =>
      %(log = "log/x.log"\n  config.semantic_logger.add_appender(file_name: log, filter: ->(log) { true })),
    "a local variable named as an implicit block parameter" =>
      "config.semantic_logger.add_appender(appender: :syslog, level: it)",
    "a local variable in a parameter's default value" =>
      "config.semantic_logger.add_appender(appender: :syslog, filter: ->(log, min = threshold) { log.level == min })",
    "a local variable in a keyword parameter's default value" =>
      "config.semantic_logger.add_appender(appender: :syslog, filter: ->(log, level: threshold) { true })",
    "a call chained onto its result" =>
      "config.semantic_logger.add_appender(appender: :syslog).name = Name.new(1)"
  }.each do |what, added|
    test "keeps in place an appender that reads #{what}" do
      write("config/environments/production.rb", ENVIRONMENT.sub("config.enable_reloading = true", added))

      run_generator

      assert_file "config/environments/production.rb" do |config|
        assert_includes config, added.lines.last
        assert_includes config, "config.rails_semantic_logger.appenders do"
      end
    end
  end

  test "moves an appender whose filter has a block-local variable" do
    added = "config.semantic_logger.add_appender(appender: :syslog, filter: proc { |log; level| level = log.level })"
    write("config/environments/production.rb", ENVIRONMENT.sub("config.enable_reloading = true", added))

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    appenders.add(appender: :syslog, filter: proc { |log; level| level = log.level })\n"
      refute_includes config, "config.semantic_logger.add_appender"
    end
  end

  test "leaves unchanged an environment that turns colors off only sometimes" do
    development = ENVIRONMENT.sub("config.enable_reloading = true", 'config.colorize_logging = false if ENV["CI"]')
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "config/environments/development.rb: left unchanged"
    assert_file "config/environments/development.rb", development
    assert_file "config/environments/test.rb", /formatter: \{color: \{ap: \{multiline: false\}\}\}/
  end

  {
    "assigned"                      => 'config.paths["log"] = "/var/log/shop.log"',
    "without config"                => 'paths["log"] = "/var/log/shop.log"',
    "through Rails.application"     => 'Rails.application.config.paths["log"] = "/var/log/shop.log"',
    "unshifted"                     => 'config.paths["log"].unshift("/var/log/shop.log")',
    "added"                         => 'config.paths.add "log", with: "/var/log/shop.log"',
    "added over several lines"      => %(config.paths.add(\n    "log", with: "/var/log/shop.log"\n  )),
    "added on the next line"        => %(config.paths\n    .add("log", with: "/var/log/shop.log")),
    "globbed"                       => 'config.paths["log"].glob = "*.log"',
    "tapped"                        => 'config.paths["log"].tap { |path| path.unshift("/var/log/shop.log") }',
    "set inside a tap of paths"     => 'config.paths.tap { |paths| paths["log"] = "/var/log/shop.log" }',
    "set inside a then of paths"    => 'config.paths.then { |all| all["log"] = "/var/log/shop.log" }',
    "set through a variable"        => %(all = config.paths\n  all["log"] = "/var/log/shop.log"),
    "added through safe nav"        => 'config.paths&.add("log", with: "/var/log/shop.log")',
    "through the application"       => 'Rails.application.paths["log"] = "/var/log/shop.log"',
    "config on the line above"      => %(config\n    .paths["log"] = "/var/log/shop.log"),
    "through the block parameter"   => 'app.paths["log"] = "/var/log/shop.log"',
    "through the application class" => 'Shop::Application.paths["log"] = "/var/log/shop.log"',
    "through self"                  => 'self.paths["log"] = "/var/log/shop.log"',
    "through a variable"            => %(settings = config\n  settings.paths["log"] = "/var/log/shop.log"),
    "through send"                  => 'config.send(:paths)["log"] = "/var/log/shop.log"',
    "through its method"            => 'config.method(:paths).call["log"] = "/var/log/shop.log"'
  }.each do |how, setting|
    test "leaves unchanged an environment that sets where the log file goes: #{how}" do
      production = ENVIRONMENT.sub("config.enable_reloading = true", setting)
      write("config/environments/production.rb", production)

      output = run_generator

      assert_includes output, "production.rb: left unchanged: it sets config.paths[\"log\"]"
      assert_file "config/environments/production.rb", production
    end
  end

  {
    "a read"                         => 'config.x.log_file = config.paths["log"].first',
    "a chained read"                 => 'config.x.log_dir = File.dirname(config.paths["log"].expanded.first)',
    "another path added"             => 'config.paths.add "app/services", eager_load: true',
    "a comment that mentions it"     => 'config.log_level = :info # the log file is config.paths["log"]',
    "a block comment"                => %(config.x.a = 1\n=begin\nconfig.paths["log"] = "/var/log/shop.log"\n=end),
    "another named path"             => 'config.paths["config/routes"] << "config/admin_routes.rb"',
    "another read"                   => 'config.x.log_dirs = config.paths["log"].existent_directories',
    "an asset path appended"         => 'config.assets.paths << Rails.root.join("vendor/fonts")',
    "an asset path unshifted"        => 'config.assets.paths.unshift(Rails.root.join("vendor/fonts"))',
    "an asset path on its line"      => %(config.assets\n    .paths << Rails.root.join("vendor/fonts")),
    "a paths keyword"                => 'config.x.watched = { paths: ["app/services"] }',
    "a configuration namespace path" => 'Rails.configuration.assets.paths << Rails.root.join("vendor/fonts")',
    "a paths variable"               => %(@paths = []\n  $paths = [])
  }.each do |what, line|
    test "converts an environment whose file holds #{what} of the log path" do
      write("config/environments/production.rb", ENVIRONMENT.sub("config.enable_reloading = true", line))

      run_generator

      assert_file "config/environments/production.rb", /config\.rails_semantic_logger\.appenders do/
    end
  end

  test "follows the loads to an environment that sets where the log file goes" do
    write("config/environments/staging.rb", %(require_relative "production"\n))
    qa = %(require_relative "staging"\n\nRails.application.configure do\n  ) +
         %(config.paths["log"] = "/var/log/qa.log"\nend\n)
    write("config/environments/qa.rb", qa)
    production = File.read(File.join(destination_root, "config/environments/production.rb"))

    output = run_generator

    assert_includes output, "production.rb: left unchanged: config/environments/qa.rb loads it " \
                            "(through config/environments/staging.rb), and sets config.paths"
    assert_file "config/environments/production.rb", production
  end

  test "names the log path as the reason when the environment that loads this one sets it" do
    staging = %(require_relative "production"\n\nRails.application.configure do\n  ) +
              %(config.paths["log"] = "/var/log/staging.log"\nend\n)
    write("config/environments/staging.rb", staging)

    output = run_generator

    assert_includes output, "production.rb: left unchanged: config/environments/staging.rb loads it, " \
                            "and sets config.paths[\"log\"]"
  end

  test "reads the log file that config/application.rb sets, in each environment's block" do
    log_path = 'config.paths["log"] = "/var/log/shop.log"'
    write("config/application.rb", APPLICATION.sub("config.load_defaults 8.1", log_path))

    run_generator

    assert_file "config/application.rb", %r{config\.paths\["log"\] = "/var/log/shop\.log"}
    assert_file "config/environments/production.rb",
                /appenders\.add\(file_name: RailsSemanticLogger\.default_log_file_name\(config\), /
  end

  test "leaves unchanged an environment that turns off both the log file and the screen" do
    off = "config.rails_semantic_logger.add_file_appender = false\n  " \
          "config.rails_semantic_logger.console_logger = false"
    production = ENVIRONMENT.sub("config.enable_reloading = true", off)
    write("config/environments/production.rb", production)

    output = run_generator

    assert_includes output, "production.rb: left unchanged: its appenders block would declare no appender"
    assert_file "config/environments/production.rb", production
  end

  test "converts add_file_appender and console_logger only when set to true or false" do
    computed   = 'config.rails_semantic_logger.add_file_appender = ENV["LOG_TO_FILE"].present?'
    production = ENVIRONMENT.sub("config.enable_reloading = true", computed)
    write("config/environments/production.rb", production)

    output = run_generator

    assert_includes output, "left in place, move it into config.rails_semantic_logger.appenders, as v6 removed " \
                            "this option: #{computed}"
    assert_file "config/environments/production.rb", production
  end

  test "leaves an option whose value names a local variable" do
    local      = "formatter = :json\n  config.rails_semantic_logger.format = formatter"
    production = ENVIRONMENT.sub("config.enable_reloading = true", local)
    write("config/environments/production.rb", production)

    run_generator

    assert_file "config/environments/production.rb", production
  end

  test "moves an appender whose filter is a lambda with a parameter" do
    added = "config.semantic_logger.add_appender(appender: :syslog, filter: ->(log) { log.level == :error })"
    write("config/environments/production.rb", ENVIRONMENT.sub("config.enable_reloading = true", added))

    run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "    appenders.add(appender: :syslog, filter: ->(log) { log.level == :error })\n"
      refute_includes config, "config.semantic_logger.add_appender"
      assert_valid_ruby config
    end
  end

  test "keeps the options of config/application.rb when an environment cannot take its block" do
    application = APPLICATION.sub("config.load_defaults 8.1", "config.rails_semantic_logger.format = :json")
    write("config/application.rb", application)
    write("config/environments/staging.rb",
          ENVIRONMENT.sub("config.enable_reloading = true", 'config.paths["log"] = "/var/log/staging.log"'))

    run_generator

    assert_file "config/application.rb", application
    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.rails_semantic_logger.appenders"
    end
  end

  test "finds the top level of the settings in the application's configure block, not another library's" do
    write("config/environments/production.rb", <<~RUBY)
      if defined?(Bullet)
        Bullet.configure do
          enable!
        end
      end

      Rails.application.configure do
        if ENV["SYSLOG"]
          config.logger = Syslog::Logger.new("shop")
        end
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb", /    config\.logger = Syslog::Logger\.new\("shop"\)/
  end

  test "writes no appenders block into an environment that loads another environment's settings" do
    inherited = "require_relative \"production\"\n\nRails.application.configure do\n  config.x = 1\nend\n"
    write("config/environments/staging.rb", inherited)

    output = run_generator

    assert_file "config/environments/staging.rb", inherited
    assert_includes output, "staging.rb: it loads another environment's settings"
    assert_file "config/environments/production.rb", /config\.rails_semantic_logger\.appenders do/
  end

  test "moves an added appender whose filter is a lambda" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.semantic_logger.add_appender(io: $stderr, filter: lambda { true })
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb", /    appenders\.add\(io: \$stderr, filter: lambda \{ true \}\)\n/
  end

  test "adds the appenders inside `configure do |config|`" do
    write("config/environments/production.rb", "Rails.application.configure do |config|\n  config.x = 1\nend\n")

    run_generator

    assert_file "config/environments/production.rb", /configure do \|config\|\n  # Where the logs go\./
  end

  test "changes no settings file when destroyed" do
    run_generator
    configured = %w[application.rb environments/production.rb].to_h { |path| [path, read("config/#{path}")] }

    run_generator [], behavior: :revoke

    configured.each { |path, text| assert_file "config/#{path}", text }
  end

  test "removes each call on config.logger with it" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT)
        config.logger.level = :info
        config.logger.formatter = ::Logger::Formatter.new
        config.log_formatter = ::Logger::Formatter.new
        config.log_formatter.datetime_format = "%H:%M:%S"
      end
    RUBY

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_match(/config\.log(?:ger|_formatter)\b/, config)
      assert_valid_ruby config
    end
    assert_includes output, "remove  config/environments/production.rb: config.logger.level = :info"
    assert_includes output, "remove  config/environments/production.rb: config.log_formatter.datetime_format"
    refute_includes output, "left in place"
  end

  # Removing config.logger while a call on it stays would make that call fail on nil, as
  # config.logger is nil while the settings run.
  test "keeps config.logger while a line with a condition calls it, and says what to do with each" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT)
        config.logger.level = :info
        config.logger.level = :debug if ENV["DEBUG"]
        if ENV["QUIET"]
          config.logger.silence!
        end
      end
    RUBY

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "  config.logger = ActiveSupport::Logger.new(STDOUT)\n"
      refute_includes config, "config.logger.level = :info"
      assert_match(/:debug if ENV\["DEBUG"\]\n  if ENV\["QUIET"\]\n    config\.logger\.silence!/, config)
      assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
    end

    path = "config/environments/production.rb"

    assert_includes output, "remove  #{path}: config.logger.level = :info"
    assert_includes output, "#{path}: left in place, change the lines that read what it sets, then remove it, as " \
                            "Rails Semantic Logger ignores it: config.logger = ActiveSupport::Logger.new(STDOUT)"
    assert_includes output, "#{path}: left in place, set config.log_level instead, as Rails Semantic Logger " \
                            "replaces config.logger: config.logger.level = :debug if ENV[\"DEBUG\"]"
    assert_includes output, "#{path}: left in place, remove it, as Rails Semantic Logger replaces config.logger: " \
                            "config.logger.silence!"
  end

  test "says what to do with a config.logger or config.log_formatter that has a condition" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT) if ENV["STDOUT"]
        config.log_formatter = ::Logger::Formatter.new unless ENV["JSON"]
      end
    RUBY

    output = run_generator
    path   = "config/environments/production.rb"

    assert_includes output, "#{path}: left in place, remove it, as Rails Semantic Logger ignores config.logger, " \
                            "and declare where the logs go in config.rails_semantic_logger.appenders: config.logger = "
    assert_includes output, "#{path}: left in place, remove it, as Rails Semantic Logger ignores " \
                            "config.log_formatter, and give the appenders their formatter in " \
                            "config.rails_semantic_logger.appenders: config.log_formatter = "
  end

  test "leaves unchanged an environment whose file would not be valid Ruby without its logger settings" do
    production = <<~RUBY
      Rails.application.configure do
        config.x.loggers = [config.x.audit_logger,
        config.logger = Logger.new(STDOUT)]
      end
    RUBY
    write("config/environments/production.rb", production)

    output = run_generator

    assert_file "config/environments/production.rb", production
    assert_includes output, "production.rb: left unchanged: removing the logger settings that Rails Semantic Logger " \
                            "ignores would not leave valid Ruby: remove them by hand"
  end

  test "leaves a setting that shares its line with another statement, which it cannot remove alone" do
    production = <<~RUBY
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT); config.x.audit = true
      end
    RUBY
    write("config/environments/production.rb", production)

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "config.logger = ActiveSupport::Logger.new(STDOUT); config.x.audit = true"
    end
    assert_includes output, "production.rb: left in place, give each statement of its line a line of its own, " \
                            "then run the generator again: config.logger = "
  end

  test "leaves unchanged an environment whose deprecated option shares its line with another statement" do
    production = <<~RUBY
      Rails.application.configure do
        config.rails_semantic_logger.format = :json; config.x.audit = true
      end
    RUBY
    write("config/environments/production.rb", production)

    output = run_generator

    assert_file "config/environments/production.rb", production
    assert_includes output, "production.rb: left unchanged: an appenders block would override or repeat"
    assert_includes output, "production.rb: left in place, give each statement of its line a line of its own"
  end

  test "removes the multi-line config.logger of Rails 7.2 with a comment inside its chain" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.eager_load = true

        config.logger = ActiveSupport::Logger.new(STDOUT)
          # Keep the PID and time.
          .tap  { |logger| logger.formatter = ::Logger::Formatter.new }
          # Tag each line.
          .then { |logger| ActiveSupport::TaggedLogging.new(logger) }

        config.log_tags = [ :request_id ]
      end
    RUBY

    run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "config.logger"
      refute_includes config, ".tap"
      refute_includes config, ".then"
      assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
      assert_valid_ruby config
    end
  end

  test "leaves alone the appenders of an environment that loads another one by a path" do
    loads = [
      'require_relative "../environments/production"',
      'require Rails.root.join("config/environments/production")',
      'load File.expand_path("production.rb", __dir__)',
      "load \"\#{__dir__}/production.rb\"",
      "require \"\#{__dir__}/production\"",
      "eval File.read(\"\#{__dir__}/production.rb\")",
      'require File.dirname(__FILE__) + "/production"',
      'eval File.read(File.expand_path("production.rb", __dir__)), binding, File.expand_path("production.rb", __dir__)',
      "instance_eval File.read(\"\#{__dir__}/production.rb\"), \"\#{__dir__}/production.rb\""
    ]
    loads.each do |load_line|
      write("config/environments/staging.rb", "#{load_line}\n\nRails.application.configure do\n  config.x = 1\nend\n")

      output = run_generator

      assert_includes output, "staging.rb: it loads another environment's settings", load_line
      assert_file "config/environments/staging.rb" do |config|
        refute_includes config, "config.rails_semantic_logger.appenders", load_line
      end
    end
  end

  test "names the reason of each environment that kept the settings of config/application.rb in place" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.format = :json
        end
      end
    RUBY
    write("config/environments/development.rb", <<~RUBY)
      Rails.application.configure do
        config.paths["log"] = "tmp/development.log"
      end
    RUBY

    output = run_generator

    assert_includes output, "development.rb: left unchanged: it sets config.paths[\"log\"]"
    assert_includes output,
                    "production.rb: left unchanged: config/application.rb keeps its appender settings, since " \
                    "config/environments/development.rb could not take an appenders block"
    refute_includes output, "development.rb: left unchanged: an appenders block would override"
    assert_file "config/application.rb", /config\.rails_semantic_logger\.format = :json/
  end

  test "leaves an added appender that reads __FILE__ or __LINE__, which mean something else in the block" do
    %w[__FILE__ __LINE__].each do |keyword|
      write("config/environments/production.rb", <<~RUBY)
        Rails.application.configure do
          config.semantic_logger.add_appender(file_name: File.expand_path("../log/app.log", #{keyword}.to_s))
        end
      RUBY

      output = run_generator

      assert_file "config/environments/production.rb", /^  config\.semantic_logger\.add_appender/
      assert_includes output, "left in place, move it into config.rails_semantic_logger.appenders: " \
                              "config.semantic_logger.add_appender"
    end
  end

  test "takes no setting from the text of a heredoc or an =begin comment" do
    text = <<~RUBY
      Rails.application.configure do
        config.x.banner = <<~TEXT
          config.logger = Logger.new(STDOUT)
        TEXT
        config.x.legacy = <<-TEXT
        config.logger = Logger.new(STDERR)
        TEXT
      =begin
        config.logger = Logger.new(nil)
      =end
      end
    RUBY
    write("config/environments/production.rb", text)

    output = run_generator

    refute_includes output, "left in place"
    refute_includes output, "remove "
    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "  config.x.banner = <<~TEXT\n    config.logger = Logger.new(STDOUT)\n  TEXT\n"
      assert_includes config, "  config.logger = Logger.new(STDERR)\n"
      assert_includes config, "=begin\n  config.logger = Logger.new(nil)\n=end\n"
    end
  end

  test "takes as an environment only a file with a configure block, or one that loads an environment" do
    write("config/environments/shared.rb", "module SharedSettings\n  HOSTS = %w[example.com].freeze\nend\n")
    write("config/environments/production.rb", %(require_relative "shared"\n\n#{PRODUCTION}))

    output = run_generator

    assert_file "config/environments/shared.rb", "module SharedSettings\n  HOSTS = %w[example.com].freeze\nend\n"
    assert_includes output, "skip  config/environments/shared.rb: it has no `.configure do` block"
    assert_file "config/environments/production.rb", /config\.rails_semantic_logger\.appenders do/
  end

  test "takes a file that loads a gem's file or names an environment in a condition as loading no environment" do
    loads = [
      'require "newrelic_rpm" if ENV["APP_ENV"] == "production"',
      'require "my_gem/production"',
      'require_relative "../../lib/production"'
    ]
    loads.each do |load_line|
      write("config/environments/staging.rb", "#{load_line}\n\nRails.application.configure do\n  config.x = 1\nend\n")

      output = run_generator

      refute_includes output, "staging.rb: it loads another environment's settings", load_line
      assert_file "config/environments/staging.rb" do |config|
        assert_includes config, "config.rails_semantic_logger.appenders do", load_line
      end
    end
  end

  test "takes an environment that evaluates another environment's file as loading it" do
    evals = [
      'eval File.read(File.expand_path("production.rb", __dir__))',
      'instance_eval File.read(Rails.root.join("config/environments/production.rb"))'
    ]
    evals.each do |eval_line|
      staging = "#{eval_line}\n\nRails.application.configure do\n  config.log_level = :debug\nend\n"
      write("config/environments/staging.rb", staging)

      output = run_generator

      assert_includes output, "staging.rb: it loads another environment's settings", eval_line
      assert_file "config/environments/staging.rb", staging
    end
  end

  test "takes no setting from the text of a heredoc, an =begin comment, a word list, or after __END__" do
    text = <<~RUBY
      Rails.application.configure do
        config.x.readme = <<~TEXT
          To list the appenders, use config.rails_semantic_logger.appenders.
          config.colorize_logging = false
          config.semantic_logger.add_appender(io: $stdout)
        TEXT
      =begin
        config.rails_semantic_logger.format = :json
      =end
        config.x.words = %w[
          config.logger.level
        ]
      end
      __END__
        config.logger = Logger.new(STDOUT)
    RUBY
    write("config/environments/production.rb", text)

    output = run_generator

    refute_includes output, "left in place"
    refute_includes output, "remove "
    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
      assert_includes config, "formatter: {color: {ap: {multiline: false}}})\n"
      assert_includes config, "    appenders.add_server(io: $stdout, formatter: :color)\n"
      assert_includes config, "__END__\n  config.logger = Logger.new(STDOUT)\n"
    end
  end

  test "removes a config.logger chain whose calls start with &." do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT)
          &.tap { |logger| logger.level = :info }
      end
    RUBY

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      refute_includes config, "&.tap"
      refute_includes config, "config.logger"
      assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
      assert_valid_ruby config
    end
    refute_includes output, "left"
  end

  test "leaves a comparison with config.logger, and the config.logger that it reads" do
    write("config/environments/production.rb", <<~RUBY)
      Rails.application.configure do
        config.logger = ActiveSupport::Logger.new(STDOUT)
        config.x.quiet = config.logger == nil
      end
    RUBY

    output = run_generator

    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "  config.logger = ActiveSupport::Logger.new(STDOUT)\n"
      assert_includes config, "config.x.quiet = config.logger == nil"
      assert_includes config, "config.rails_semantic_logger.appenders do |appenders|"
    end
    assert_includes output, "left in place, change the lines that read what it sets, then remove it"
  end

  # The block's screen lines declare exactly the appenders that the engine adds by default, so that a
  # change to the engine's defaults fails here.
  test "declares, in the block's screen lines, the appenders that the engine adds by default" do
    run_generator

    declared = declared_appenders(read("config/environments/test.rb"))

    assert_equal engine_default_screen_appenders, [declared.server.map(&:first), declared.console.map(&:first)]
    assert_equal RailsSemanticLogger.default_log_file_name(Rails.application.config),
                 declared.first.first[:file_name]
  end

  private

  # The appenders that the generated block declares, run against a config of its own.
  def declared_appenders(text)
    block    = text[/^  config\.rails_semantic_logger\.appenders do.*?^  end\n/m]
    declared = RailsSemanticLogger::Appenders.new
    options  = Object.new
    options.define_singleton_method(:appenders) { |&declare| declare.call(declared) }
    rails  = Rails.application.config
    config = Struct.new(:rails_semantic_logger, :root, :paths).new(options, rails.root, rails.paths)
    Struct.new(:config).new(config).instance_eval(block, __FILE__, __LINE__)
    declared
  end

  # Returns [Array<Array<Hash>>] the arguments of the server and the console appenders that the engine
  # adds when the application declares none.
  def engine_default_screen_appenders
    added      = []
    options    = Rails.application.config.rails_semantic_logger
    remembered = RailsSemanticLogger.send(:reset_server_appenders)
    # Semantic Logger returns no appender for one that it ignored, so the engine keeps none.
    record     = lambda do |**args|
      added << args
      nil
    end
    SemanticLogger.stub(:add_appender, record) do
      SemanticLogger.appenders.stub(:console_output?, false) do
        options.stub(:appenders?, false) do
          options.stub(:appenders, RailsSemanticLogger::Appenders.new) do
            RailsSemanticLogger.add_server_appenders
            server = added.dup
            added.clear
            RailsSemanticLogger.add_console_appenders
            [server, added]
          end
        end
      end
    end
  ensure
    RailsSemanticLogger.send(:reset_server_appenders, remembered)
  end

  def assert_valid_ruby(source)
    refute_nil Ripper.sexp(source), "not valid Ruby:\n#{source}"
  end

  def write(path, content)
    full = File.join(destination_root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def read(path) = File.read(File.join(destination_root, path))
end
