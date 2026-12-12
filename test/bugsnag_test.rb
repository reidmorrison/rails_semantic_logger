require_relative "test_helper"
require "open3"

class BugsnagTest < Minitest::Test
  describe "Bugsnag's logger" do
    # Bugsnag is not in the bundle, so this boots the dummy app in a process of its own, with a stand-in
    # for Bugsnag whose railtie gives Bugsnag Rails.logger from a before_initialize hook, as Bugsnag 6's
    # does. Defined after this gem's engine, as when Bugsnag is listed after this gem in the Gemfile, so
    # that its hook runs after the engine's.
    it "is the engine's instance, with the level that the application's initializers set" do
      script = <<~RUBY
        ENV["RAILS_ENV"] = "test"
        require "sidekiq/cli"
        require #{File.expand_path('dummy/config/application', __dir__).inspect}

        module Bugsnag
          class Configuration
            attr_accessor :logger
          end

          def self.configuration
            @configuration ||= Configuration.new
          end

          def self.configure(_validate_api_key = true)
            yield configuration
          end

          class Railtie < Rails::Railtie
            config.before_initialize { Bugsnag.configure(false) { |config| config.logger = Rails.logger } }
          end
        end

        # As config/initializers/bugsnag.rb in an application that logs only Bugsnag's warnings.
        Rails.application.class.initializer("bugsnag_level", after: :load_config_initializers) do
          Bugsnag.configuration.logger.level = :warn
        end
        Rails.application.initialize!

        logger = Bugsnag.configuration.logger
        print [
          logger.equal?(RailsSemanticLogger::Engine.bugsnag_logger),
          logger.level,
          Rails.logger.level == SemanticLogger.default_level
        ].inspect
      RUBY
      # The Gemfile that this process was set up with, such as an appraisal's (see the Active Job test).
      gemfile        = Bundler.definition.lockfile.to_s.delete_suffix(".lock")
      output, status = Open3.capture2e({"BUNDLE_GEMFILE" => gemfile}, RbConfig.ruby, "-e", script)

      assert_predicate status, :success?, output
      # The engine's instance, at the level that the initializer set, which Rails.logger does not have.
      assert_equal "[true, :warn, true]", output.lines.last
    end
  end
end
