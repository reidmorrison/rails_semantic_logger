require_relative "../../test_helper"
require "rails/commands/server/server_command"
require "rails_semantic_logger/extensions/rails/server"

class RailsServerTest < Minitest::Test
  describe "Rails::Server#log_to_stdout" do
    let(:server) { Rails::Server.allocate }

    it "replaces Rails' method, which broadcasts a new stdout logger, and keeps it private" do
      assert_includes Rails::Server.private_instance_methods(false), :log_to_stdout
      path, = Rails::Server.instance_method(:log_to_stdout).source_location

      assert_match %r{rails_semantic_logger/extensions/rails/server\.rb\z}, path
    end

    it "builds the application, then adds the server appenders instead of broadcasting" do
      calls = []
      server.stub(:wrapped_app, -> { calls << :wrapped_app }) do
        RailsSemanticLogger.stub(:add_server_appenders, -> { calls << :add_server_appenders }) do
          ActiveSupport::Logger.stub(:new, ->(*) { flunk "Rails' stdout logger was built" }) do
            server.send(:log_to_stdout)
          end
        end
      end

      assert_equal %i[wrapped_app add_server_appenders], calls
    end
  end
end
