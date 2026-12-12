require_relative "../../test_helper"
require "open3"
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

    # Rails' method is private, which method_defined? does not see, so that the extension would define
    # its own over Rails' without removing it, and Ruby, with warnings on, would warn that the method was
    # redefined. This process has loaded the extension already, so a process of its own loads it.
    it "replaces Rails' method without a warning that it was redefined" do
      script = <<~RUBY
        require "rails"
        require "rails/command"
        require "rails/commands/server/server_command"
        require "rails_semantic_logger/extensions/rails/server"
      RUBY
      # The dummy app's boot.rb points BUNDLE_GEMFILE at the root Gemfile, which this process passes on,
      # so give the child the Gemfile that this process was set up with, such as an appraisal's (see
      # test/active_job_test.rb).
      gemfile           = Bundler.definition.lockfile.to_s.delete_suffix(".lock")
      _out, err, status = Open3.capture3({"BUNDLE_GEMFILE" => gemfile}, RbConfig.ruby, "-W", "-e", script)

      assert_predicate status, :success?, err
      refute_includes err, "method redefined"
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
