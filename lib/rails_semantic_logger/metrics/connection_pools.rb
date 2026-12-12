module RailsSemanticLogger
  module Metrics
    # Reports the state of Active Record's connection pools each time that Semantic Logger collects the
    # metrics, with OpenTelemetry's database connection pool conventions:
    #
    # * `db.client.connection.count`: the open connections, by `db.client.connection.state`, `used` or
    #   `idle`. A connection that a thread checked out and never returned before it ended, which Rails
    #   calls dead, is `used` until Rails reclaims it, as no other thread can use it.
    # * `db.client.connection.limit`: the most connections allowed. Left out when there is no limit.
    # * `db.client.connection.pending_requests`: the threads waiting for a connection.
    #
    # The pool's name, `db.client.connection.pool.name`, is that of its database configuration, such as
    # `primary`. Pools of the same name, such as two that were connected with a Hash, are added together.
    #
    # Reading a pool takes its lock for a moment, and checks out no connection. Listing the pools builds,
    # from the thread that collects the metrics, the pool of each database configuration that this
    # process has yet to use, as Active Record builds each on first use: in a process just forked, such
    # as a Puma worker, every pool, since Active Record discards them as it forks. Building one opens no
    # connection, though the first can start Active Record's reaper thread.
    class ConnectionPools
      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[db.client.connection.pool.name db.client.connection.state].freeze

      # Reports the pools through the logger of Active Record, once it has loaded, which this does not
      # load. Semantic Logger asks for them only while a metric appender collects the metrics.
      def self.attach
        ActiveSupport.on_load(:active_record) do
          ::ActiveRecord::Base.logger.observe_metrics do |metrics|
            # Builds the pools that this process has yet to use (see the class comment).
            ConnectionPools.new(::ActiveRecord::Base.connection_handler.connection_pool_list(:all)).report(metrics)
          end
        end
      end

      # pools: [Array<ActiveRecord::ConnectionAdapters::ConnectionPool>]
      #   Each pool is reported once: Active Record lists one that several roles share, as they do in
      #   transactional tests, once for each role.
      def initialize(pools)
        @pools = pools.uniq
      end

      # Reports the current state of the pools to `metrics`, as Semantic Logger's observe_metrics yields.
      def report(metrics)
        @pools.group_by { |pool| pool.db_config.name }.each do |name, pools|
          report_pool(metrics, {"db.client.connection.pool.name" => name}, pools.map(&:stat))
        end
      end

      private

      def report_pool(metrics, dimensions, stats)
        used = total(stats, :busy) + total(stats, :dead)
        {"used" => used, "idle" => total(stats, :idle)}.each do |state, count|
          metrics.up_down_counter("db.client.connection.count", count,
                                  unit:       "{connection}",
                                  dimensions: dimensions.merge("db.client.connection.state" => state))
        end
        metrics.up_down_counter("db.client.connection.pending_requests", total(stats, :waiting),
                                unit: "{request}", dimensions: dimensions)

        # A pool without a limit has no size, on Rails 8.1 and later.
        return unless stats.all? { |stat| stat[:size] }

        metrics.up_down_counter("db.client.connection.limit", total(stats, :size),
                                unit: "{connection}", dimensions: dimensions)
      end

      def total(stats, key)
        stats.sum { |stat| stat[key] }
      end
    end
  end
end
