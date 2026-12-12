require_relative "../../test_helper"

module ActiveSupportExtensions
  class LoggerTest < Minitest::Test
    describe "ActiveSupport::Logger.new" do
      it "returns a Semantic Logger logger when given no destination" do
        logger = ActiveSupport::Logger.new

        assert_kind_of SemanticLogger::Logger, logger
      end

      # Such as Webpacker's ActiveSupport::Logger.new(STDOUT), whose output must reach its destination.
      it "returns a real logger that writes to the destination it is given" do
        io     = StringIO.new
        logger = ActiveSupport::Logger.new(io)
        logger.info("Written")

        assert_instance_of ActiveSupport::Logger, logger
        assert_includes io.string, "Written"
      end
    end
  end
end
