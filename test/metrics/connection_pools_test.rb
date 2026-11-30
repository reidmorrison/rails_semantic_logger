require_relative "../test_helper"

module Metrics
  class ConnectionPoolsTest < Minitest::Test
    # Keeps what is reported, as the object that Semantic Logger's observe_metrics yields would send it.
    class Reported < Hash
      def up_down_counter(name, value, unit:, dimensions:)
        raise ArgumentError, "Reported twice: #{name} #{dimensions}" if key?([name, dimensions])

        self[[name, dimensions]] = [value, unit]
      end
    end

    describe RailsSemanticLogger::Metrics::ConnectionPools do
      def pool(name: "primary", **stat)
        stat = {size: 5, connections: 5, busy: 2, dead: 2, idle: 1, waiting: 3}.merge(stat)
        Struct.new(:db_config, :stat).new(Struct.new(:name).new(name), stat)
      end

      def report(*pools)
        Reported.new.tap { |metrics| RailsSemanticLogger::Metrics::ConnectionPools.new(pools).report(metrics) }
      end

      def key(name, pool: "primary", state: nil)
        dimensions = {"db.client.connection.pool.name" => pool}
        dimensions["db.client.connection.state"] = state if state
        ["db.client.connection.#{name}", dimensions]
      end

      it "reports the connections by state, with the dead ones as used, the limit and the waiting threads" do
        assert_equal(
          {
            key("count", state: "used") => [4, "{connection}"],
            key("count", state: "idle") => [1, "{connection}"],
            key("pending_requests")     => [3, "{request}"],
            key("limit")                => [5, "{connection}"]
          },
          report(pool)
        )
      end

      it "reports each pool by its name, and adds up those of the same name" do
        reported = report(pool, pool(busy: 1, dead: 0), pool(name: "animals", size: 7))

        assert_equal [5, "{connection}"], reported[key("count", state: "used")]
        assert_equal [10, "{connection}"], reported[key("limit")]
        assert_equal [7, "{connection}"], reported[key("limit", pool: "animals")]
      end

      it "reports once a pool that several roles share" do
        shared = pool

        assert_equal report(shared), report(shared, shared)
      end

      it "reports no limit when a pool of that name has none" do
        reported = report(pool, pool(size: nil))

        refute reported.key?(key("limit"))
        assert_equal [6, "{request}"], reported[key("pending_requests")]
      end

      it "reports the pools of Active Record through its logger, each time the metrics are collected" do
        metrics = semantic_logger_metrics { RailsSemanticLogger::Metrics::ConnectionPools.attach }

        assert_metric(metrics, name: "db.client.connection.limit", kind: :up_down_counter,
                               value: ::ActiveRecord::Base.connection_pool.size, unit: "{connection}",
                               dimensions: {"db.client.connection.pool.name" => "primary"},
                               scope: "ActiveRecord::Base")
      end
    end
  end
end
