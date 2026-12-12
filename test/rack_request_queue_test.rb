require_relative "test_helper"

class RackRequestQueueTest < Minitest::Test
  describe RailsSemanticLogger::Rack::RequestQueue do
    let(:now) { 1_796_002_794.5 }

    def duration_ms(env) = RailsSemanticLogger::Rack::RequestQueue.new(env, now: now).duration_ms

    def request_start(value) = duration_ms("HTTP_X_REQUEST_START" => value)

    it "reads seconds, milliseconds, microseconds and nanoseconds, with or without t=" do
      ["1796002794.25", "t=1796002794.250", "1796002794250", "t=1796002794250", "t=1796002794250000",
       "1796002794250000", "1796002794250000000", "t=1796002794250000000", " t=1796002794.25 "].each do |value|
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
       "9" * 400, "0", "1#{'0' * 20}", "1796002794.#{'2' * 21}"].each { |value| assert_nil request_start(value), value }
    end

    it "builds no Float of a number of hundreds of digits, which Ruby warns is out of range" do
      verbose  = $VERBOSE
      $VERBOSE = true

      assert_silent { request_start("9" * 400) }
    ensure
      $VERBOSE = verbose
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
      %w[1796002855 1795999194].each do |value|
        assert_nil duration_ms("HTTP_X_REQUEST_START" => value, "puma.request_body_wait" => 5_000.0), value
      end
    end

    it "is zero for a time up to a minute in the future, as from a proxy whose clock is ahead, in any unit" do
      %w[1796002795 1796002794501 1796002794500100 1796002794500000001 1796002854.5 t=1796002854500].each do |value|
        assert_in_delta 0.0, request_start(value), 0.0, value
      end
    end

    it "is nil for a time over a minute in the future, in any unit" do
      %w[1796002855 1796002854501 1796002854500001 1796002855000000000].each do |value|
        assert_nil request_start(value), value
      end
    end

    it "is nil for a wait of over an hour, in any unit" do
      %w[1795999194 1795999194000 1795999194000000 1795999194000000000].each do |value|
        assert_nil request_start(value), value
      end
    end

    it "reads a wait of up to an hour" do
      assert_in_delta 3_599_500, request_start("1795999195"), 0.01
    end
  end
end
