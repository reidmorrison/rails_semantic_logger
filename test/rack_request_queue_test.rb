require_relative "test_helper"

class RackRequestQueueTest < Minitest::Test
  describe RailsSemanticLogger::Rack::RequestQueue do
    let(:now) { 1_796_002_794.5 }

    def duration_ms(env) = RailsSemanticLogger::Rack::RequestQueue.new(env, now: now).duration_ms

    def request_start(value) = duration_ms("HTTP_X_REQUEST_START" => value)

    it "reads seconds, milliseconds and microseconds, with or without t=" do
      ["1796002794.25", "t=1796002794.250", "1796002794250", "t=1796002794250", "t=1796002794250000",
       "1796002794250000", " t=1796002794.25 "].each do |value|
        assert_in_delta 250, request_start(value), 0.01, value
      end
    end

    it "reads X-Queue-Start when X-Request-Start is missing or has no valid time" do
      [nil, "", "now", "t=1"].each do |value|
        env = {"HTTP_X_REQUEST_START" => value, "HTTP_X_QUEUE_START" => "t=1796002793.5"}

        assert_in_delta 1_000, duration_ms(env), 0.01
      end
    end

    it "prefers X-Request-Start" do
      env = {"HTTP_X_REQUEST_START" => "t=1796002794.25", "HTTP_X_QUEUE_START" => "t=1796002793.5"}

      assert_in_delta 250, duration_ms(env), 0.01
    end

    it "is nil without a header" do
      assert_nil duration_ms({})
    end

    it "is nil for a time that is not valid" do
      ["", "t=", "now", "-1796002794", "1796002794.25s", "t=1796002794.2, t=1796002794.3", "1.2.3", "1e9",
       "9" * 400, "0"].each { |value| assert_nil request_start(value), value }
    end

    it "reads X-Queue-Start when X-Request-Start is not valid UTF-8" do
      env = {"HTTP_X_REQUEST_START" => "t=\xff", "HTTP_X_QUEUE_START" => "t=1796002793.5"}

      assert_in_delta 1_000, duration_ms(env), 0.01
    end

    it "leaves out how long Puma waited for the body" do
      env = {"HTTP_X_REQUEST_START" => "t=1796002793.5", "puma.request_body_wait" => 600.0}

      assert_in_delta 400, duration_ms(env), 0.01
    end

    it "is zero when Puma waited for the body for longer than since the proxy's time" do
      env = {"HTTP_X_REQUEST_START" => "t=1796002793.5", "puma.request_body_wait" => 1_200}

      assert_in_delta(0.0, duration_ms(env))
    end

    it "ignores an implausible time however long Puma waited for the body" do
      %w[1796002795 1795999194].each do |value|
        assert_nil duration_ms("HTTP_X_REQUEST_START" => value, "puma.request_body_wait" => 5_000.0), value
      end
    end

    it "is nil for a time in the future" do
      %w[1796002795 1796002794501 1796002794500100].each { |value| assert_nil request_start(value), value }
    end

    it "is nil for a wait of over an hour, in any unit" do
      %w[1795999194 1795999194000 1795999194000000].each { |value| assert_nil request_start(value), value }
    end

    it "reads a wait of up to an hour" do
      assert_in_delta 3_599_500, request_start("1795999195"), 0.01
    end
  end
end
