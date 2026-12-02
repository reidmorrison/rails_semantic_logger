# Sends a few log entries and metrics of known values through Semantic Logger's OTLP appenders to the
# demo's Collector, then checks that ClickHouse holds exactly those values: the fields of each log entry,
# its trace, a counter, and the percentiles of two histograms, with the percentile query that the
# dashboards use. check_dashboards.rb proves that every panel has data; this proves that the data is
# right.
#
# It runs on this host, with this checkout's bundle, against a running demo:
#
#   bundle exec ruby demo/check_values.rb
#
# Its entries and metrics are those of a service of their own, `value-check`, and of this run only, by
# a resource attribute of the run's own id, so that the demo's data and earlier runs do not count.
#
# Environment:
#   OTEL_EXPORTER_OTLP_ENDPOINT: the Collector; default http://localhost:4318
#   CLICKHOUSE_URL:              default http://localhost:8123
require "bundler/setup"
require "json"
require "net/http"
require "securerandom"
require "uri"

class ValueCheck
  SERVICE    = "value-check".freeze
  TRACE_ID   = "5b8efff798038103d269b633813fc60c".freeze
  # How long the rows may take to arrive: the Collector writes them to ClickHouse within seconds.
  WAIT       = 60
  # The percentile query of the dashboards, and of the ClickHouse guide: each positive bucket at its
  # middle, and the zeros of ZeroCount first, at 0.
  PERCENTILE = <<~SQL.freeze
    SELECT quantileExactWeighted(%<level>s)(
             if(i = 1, 0, pow(2, (PositiveOffset + i - 2 + 0.5) * pow(2, -Scale))), c
           ) AS percentile
    FROM otel.otel_metrics_exponential_histogram
    ARRAY JOIN arrayPushFront(PositiveBucketCounts, ZeroCount) AS c,
               arrayEnumerate(arrayPushFront(PositiveBucketCounts, ZeroCount)) AS i
    WHERE %<run>s AND MetricName = '%<metric>s' AND c > 0
  SQL

  def initialize(clickhouse_url:)
    @clickhouse = URI(clickhouse_url)
    @run        = SecureRandom.hex(8)
  end

  # Returns [Array<String>] a line for each value that is not what was sent, empty when all are.
  def failures
    send_values
    log_failures + counter_failures + histogram_failures
  end

  private

  # Sends from a child process, as Semantic Logger sends the entries and metrics still waiting when the
  # process exits, metrics included, which a flush would not.
  def send_values
    pid = fork do
      require "semantic_logger"

      # Given to each appender, so that an OTEL_SERVICE_NAME of the shell does not name another service.
      resource = {"value_check.run" => @run}
      SemanticLogger.add_appender(appender: :otlp, application: SERVICE, resource_attributes: resource)
      SemanticLogger.add_appender(metric: :otlp, interval: 10, application: SERVICE, resource_attributes: resource)

      logger = SemanticLogger["Orders"]
      SemanticLogger.named_tagged(request_id: "req-1", trace_id: TRACE_ID) do
        logger.info("Created order", order_id: 42, total: 19.99)
        logger.increment("orders.created", dimensions: {plan: "pro"})
        logger.time("orders.charge", duration: 20, dimensions: {gateway: "stripe"})
      end
      # Most charges need no retry: the percentiles of this histogram must count its zeros.
      [0, 0, 0, 2].each { |retries| logger.record("orders.charge.retries", retries, unit: "{retry}") }
      logger.warn("Payment retried", attempt: 2)
      logger.error(ArgumentError.new("no route matches [GET] /missing"))
    end
    _, status = Process.wait2(pid)
    raise "the process that sends the values failed: #{status}" unless status.success?
  end

  def run_filter = "ServiceName = '#{SERVICE}' AND ResourceAttributes['value_check.run'] = '#{@run}'"

  def log_failures
    logs     = wait_for(<<~SQL) { |rows| rows.size >= 3 }
      SELECT Body, SeverityText, ScopeName, TraceId, LogAttributes
      FROM otel.otel_logs WHERE #{run_filter} ORDER BY Timestamp
    SQL
    created  = logs.find { |row| row["Body"] == "Created order" } || {}
    failed   = logs.find { |row| row["SeverityText"] == "error" } || {}
    problems = []
    check(problems, "log bodies", logs.map { |row| row["Body"] },
          ["Created order", "Payment retried", "ArgumentError: no route matches [GET] /missing"])
    check(problems, "logger", created["ScopeName"], "Orders")
    check(problems, "order_id", created.dig("LogAttributes", "order_id"), "42")
    check(problems, "request_id", created.dig("LogAttributes", "request_id"), "req-1")
    # The trace_id named tag is the entry's trace, not an attribute of its own.
    check(problems, "trace id", created["TraceId"], TRACE_ID)
    check(problems, "trace_id attribute", created.dig("LogAttributes", "trace_id"), nil)
    check(problems, "exception.type", failed.dig("LogAttributes", "exception.type"), "ArgumentError")
    problems
  end

  def counter_failures
    # A sum without GROUP BY is one row, of 0 until the metric arrives.
    created = wait_for(<<~SQL) { |rows| rows.first&.fetch("created", 0).to_f.positive? }
      SELECT sum(Value) AS created FROM otel.otel_metrics_sum
      WHERE #{run_filter} AND MetricName = 'orders.created' AND Attributes['plan'] = 'pro'
    SQL
    problems = []
    check(problems, "orders.created", created.first&.fetch("created"), 1)
    problems
  end

  def histogram_failures
    problems = []
    charges  = wait_for(<<~SQL) { |rows| rows.first&.fetch("charges", 0).to_i.positive? }
      SELECT sum(Count) AS charges FROM otel.otel_metrics_exponential_histogram
      WHERE #{run_filter} AND MetricName = 'orders.charge' AND Attributes['gateway'] = 'stripe'
    SQL
    check(problems, "orders.charge count", charges.first&.fetch("charges").to_i, 1)
    # The charge took 20 ms, and the middle of the bucket that holds it can be just below it. With no
    # zeros recorded, the empty zero bucket must not become the minimum.
    within(problems, "orders.charge p95", percentile(0.95, "orders.charge"), 0.019..0.05)
    within(problems, "orders.charge minimum", percentile(0, "orders.charge"), 0.019..0.05)

    # Of the retries 0, 0, 0, and 2: without its zeros, the median would be about 2. No row at all would
    # also read as 0, so the 95th percentile checks that the histogram arrived, with its positive bucket.
    retries = wait_for(<<~SQL) { |rows| rows.first&.fetch("charges", 0).to_i.positive? }
      SELECT sum(Count) AS charges FROM otel.otel_metrics_exponential_histogram
      WHERE #{run_filter} AND MetricName = 'orders.charge.retries'
    SQL
    check(problems, "orders.charge.retries count", retries.first&.fetch("charges").to_i, 4)
    check(problems, "orders.charge.retries median", percentile(0.5, "orders.charge.retries"), 0.0)
    within(problems, "orders.charge.retries p95", percentile(0.95, "orders.charge.retries"), 1.9..2.1)
    problems
  end

  # Returns [Float] the percentile, such as 0.95, of the histogram.
  def percentile(level, metric)
    query(format(PERCENTILE, level: level, run: run_filter, metric: metric)).first&.fetch("percentile").to_f
  end

  def check(problems, what, actual, wanted)
    problems << "#{what}: #{actual.inspect}, not #{wanted.inspect}" unless actual == wanted
  end

  def within(problems, what, actual, range)
    problems << "#{what}: #{actual}, not within #{range}" unless range.cover?(actual)
  end

  # Returns the rows of the query once the block accepts them, or the last rows after WAIT seconds,
  # raising the last error of the query instead, when it never answered, such as for a mistake in it.
  def wait_for(sql)
    deadline = Time.now + WAIT
    rows     = []
    error    = nil
    until Time.now > deadline
      begin
        rows  = query(sql)
        error = nil
      rescue StandardError => e
        error = e
      end
      return rows if !error && yield(rows)

      sleep 1
    end
    raise error if error

    rows
  end

  # Returns [Array<Hash>] the rows of the query, from ClickHouse's HTTP interface, as the demo's user.
  def query(sql)
    uri          = @clickhouse.dup
    uri.query    = "default_format=JSONEachRow"
    request      = Net::HTTP::Post.new(uri)
    request.body = sql
    request.basic_auth("dev", "dev")
    response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
    raise "ClickHouse: #{response.code} #{response.body}" unless response.is_a?(Net::HTTPSuccess)

    response.body.each_line.map { |line| JSON.parse(line) }
  end
end

if $PROGRAM_NAME == __FILE__
  failures = ValueCheck.new(clickhouse_url: ENV.fetch("CLICKHOUSE_URL", "http://localhost:8123")).failures
  puts failures.empty? ? "ok   every value is what was sent" : failures.map { |failure| "FAIL #{failure}" }
  exit(failures.empty? ? 0 : 1)
end
