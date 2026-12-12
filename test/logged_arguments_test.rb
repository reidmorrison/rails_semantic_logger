require_relative "test_helper"

class LoggedArgumentsTest < Minitest::Test
  describe RailsSemanticLogger::LoggedArguments do
    def json(*arguments)
      JSON.parse(RailsSemanticLogger::LoggedArguments.json(arguments))
    end

    it "keeps the text of a binary String whose bytes are UTF-8" do
      assert_equal ["café"], json("café".b)
    end

    it "replaces the bytes of a binary String that are not UTF-8" do
      assert_equal ["�", "caf�"], json("\xFF".b, "caf\xC3".b)
    end

    it "replaces the invalid bytes of a String marked as UTF-8" do
      assert_equal ["a�b"], json((+"a\xFFb").force_encoding(Encoding::UTF_8))
    end

    it "converts a String in another encoding" do
      assert_equal ["café"], json("café".encode(Encoding::ISO_8859_1))
    end

    it "keeps the bytes of a String in an encoding that Ruby cannot convert, rather than raising" do
      assert_equal ["x+-y"], json((+"x+-y").force_encoding(Encoding::UTF_7))
    end

    it "writes a Float that is not finite as a String" do
      assert_equal ["NaN", {"ratio" => "Infinity"}, 1.5], json(Float::NAN, {"ratio" => Float::INFINITY}, 1.5)
    end

    it "writes a Symbol as its name, made valid as a String is" do
      assert_equal ["abc", "a\uFFFD", {"k" => "v", "caf\uFFFD" => 1}],
                   json(:abc, "a\xFF".b.to_sym, {k: :v, "caf\xC3".b.to_sym => 1})
    end

    it "makes the keys and values of a Hash safe, however deeply nested" do
      assert_equal [{"caf�" => ["�"]}], json({"caf\xC3".b => ["\xFF".b]})
    end

    it "writes a record that has a GlobalID as its GlobalID" do
      record = Sample.new.tap { |sample| sample.id = 7 }

      assert_equal ["gid://dummy/Sample/7"], json(record)
    end

    # A new record has no id, so its GlobalID raises: the record is written as JSON writes it.
    it "writes a record that has no GlobalID as itself, rather than raising" do
      written = json(Sample.new).first

      assert_includes written.to_s, "Sample"
      refute_includes written.to_s, "gid://"
    end

    it "leaves the arguments unchanged" do
      string    = "\xFF".b
      arguments = [string, {"key".b => string}]
      RailsSemanticLogger::LoggedArguments.json(arguments)

      assert_equal Encoding::BINARY, string.encoding
      assert_equal [string, {"key".b => string}], arguments
    end
  end
end
