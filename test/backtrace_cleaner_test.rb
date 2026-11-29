require_relative "test_helper"

class BacktraceCleanerTest < Minitest::Test
  describe RailsSemanticLogger::BacktraceCleaner do
    let(:rails_cleaner) do
      ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
        cleaner.add_filter { |line| line.delete_prefix("/gems/") }
        cleaner.add_silencer { |line| line.start_with?("rack") }
      end
    end

    let(:cleaner) { RailsSemanticLogger::BacktraceCleaner.new(rails_cleaner) }

    it "keeps the lines that the cleaner keeps" do
      assert_equal ["app/a.rb:1"], cleaner.clean(["app/a.rb:1", "/gems/rack/b.rb:2"])
    end

    it "keeps the silenced lines, filtered, when the cleaner keeps none" do
      assert_equal ["rack/b.rb:2", "rack/c.rb:3"], cleaner.clean(["/gems/rack/b.rb:2", "/gems/rack/c.rb:3"])
    end

    it "follows the silencers that the application adds later" do
      rails_cleaner.add_silencer { |line| line.start_with?("app") }

      assert_equal ["app/a.rb:1", "rack/b.rb:2"], cleaner.clean(["app/a.rb:1", "/gems/rack/b.rb:2"])
    end
  end
end
