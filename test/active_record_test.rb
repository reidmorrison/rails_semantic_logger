require_relative "test_helper"

class ActiveRecordTest < Minitest::Test
  describe "ActiveRecord" do
    let(:name_query_sql) do
      'SELECT "samples".* FROM "samples" WHERE "samples"."name" = ? ORDER BY "samples"."id" ASC LIMIT ?'
    end

    # Emit a sql.active_record event with a controlled payload so the metadata branches
    # (async / lock_wait / cached) can be asserted deterministically.
    def instrument_sql(**payload)
      semantic_logger_events do
        ActiveSupport::Notifications.instrument(
          "sql.active_record",
          {sql: "SELECT 1", name: "Sample Load"}.merge(payload)
        )
      end
    end

    describe "logs" do
      it "sql" do
        expected_sql = 'SELECT "samples".* FROM "samples" ORDER BY "samples"."id" ASC LIMIT ?'

        messages = semantic_logger_events do
          Sample.first
        end

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:   expected_sql,
            binds: {limit: 1}
          }
        )
        refute messages[0].payload.key?(:allocations), messages[0].payload
      end

      it "records no backtrace by default" do
        assert_nil semantic_logger_events { Sample.first }.first.backtrace
      end

      it "sql with query cache" do
        messages = semantic_logger_events do
          Sample.cache { 2.times { Sample.where(name: "foo").first } }
        end

        assert_equal 2, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:   name_query_sql,
            binds: {name: "foo", limit: 1}
          }
        )

        assert_semantic_logger_event(
          messages[1],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:    name_query_sql,
            binds:  {name: "foo", limit: 1},
            cached: true
          }
        )
      end

      it "single bind value" do
        messages = semantic_logger_events do
          Sample.where(name: "Jack").first
        end

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:   name_query_sql,
            binds: {name: "Jack", limit: 1}
          }
        )
      end

      it "filtered bind value" do
        filter_params_setting %i[name] do
          messages = semantic_logger_events do
            Sample.where(name: "Jack").first
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :debug,
            name:             "ActiveRecord::Base",
            message:          "Sample Load",
            payload_includes: {
              sql:   name_query_sql,
              binds: {name: "[FILTERED]", limit: 1}
            }
          )
        end
      end

      it "filtered bind value when filter_parameters set as regex" do
        filter_params_regex_setting %i[name] do
          messages = semantic_logger_events do
            Sample.where(name: "Jack").first
          end

          assert_equal 1, messages.count, messages

          assert_semantic_logger_event(
            messages[0],
            level:            :debug,
            name:             "ActiveRecord::Base",
            message:          "Sample Load",
            payload_includes: {
              sql:   name_query_sql,
              binds: {name: "[FILTERED]", limit: 1}
            }
          )
        end
      end

      it "multiple bind values" do
        expected_sql =
          'SELECT "samples".* FROM "samples" WHERE "samples"."age" BETWEEN ? AND ? ORDER BY "samples"."id" ASC LIMIT ?'

        messages = semantic_logger_events do
          Sample.where(age: 2..21).first
        end

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:   expected_sql,
            binds: {age: [2, 21], limit: 1}
          }
        )
      end

      it "works with an IN clause" do
        expected_sql =
          'SELECT "samples".* FROM "samples" WHERE "samples"."age" IN (?, ?) ORDER BY "samples"."id" ASC LIMIT ?'

        messages = semantic_logger_events do
          Sample.where(age: [2, 3]).first
        end

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "Sample Load",
          payload_includes: {
            sql:   expected_sql,
            binds: {age: [2, 3], limit: 1}
          }
        )
      end

      it "keys binds without a column name by their parameter position" do
        sql = 'SELECT * FROM "samples" WHERE "samples"."name" = ? AND "samples"."age" = ?'

        messages = semantic_logger_events do
          Sample.connection.select_all(sql, "SQL", ["foo", 2])
        end

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActiveRecord::Base",
          message:          "SQL",
          payload_includes: {
            sql:   sql,
            binds: {"$1": "foo", "$2": 2}
          }
        )
      end

      # Adapters and gems can still instrument binds as `[column, value]` pairs or as other objects
      # that name their column, and Rails 7.2 to 8.1 filter those by that name.
      describe "binds named by their column" do
        let(:column) { Struct.new(:name) }

        it "keys and filters a [column, value] pair by the column name" do
          filter_params_setting %i[password] do
            binds    = [[column.new("password"), "s3cret"], [column.new("age"), 2]]
            messages = instrument_sql(binds: binds, type_casted_binds: ["s3cret", 2])

            assert_equal 1, messages.count, messages
            assert_equal({password: "[FILTERED]", age: 2}, messages[0].payload[:binds])
          end
        end

        it "keys and filters a bind that responds to name by that name" do
          filter_params_setting %i[password] do
            messages = instrument_sql(binds: [column.new("password")], type_casted_binds: ["s3cret"])

            assert_equal 1, messages.count, messages
            assert_equal({password: "[FILTERED]"}, messages[0].payload[:binds])
          end
        end

        # ParameterFilter returns a copy of an Array, or of any value while a Proc filters, even when
        # it filters nothing, which must be logged as it is, not as a String.
        it "keeps an unfiltered Array bind as an Array" do
          filter_params_setting %i[password] do
            messages = instrument_sql(binds: [column.new("tags")], type_casted_binds: [%w[a b]])

            assert_equal({tags: %w[a b]}, messages[0].payload[:binds])
          end
        end

        it "keeps an unfiltered bind as it is while a Proc filters" do
          time = Time.utc(2026, 1, 2)
          filter_params_setting [->(_key, _value) {}] do
            messages = instrument_sql(binds: [column.new("created_at")], type_casted_binds: [time])

            assert_equal({created_at: time}, messages[0].payload[:binds])
          end
        end

        it "logs a value that a Proc filter masks" do
          filter_params_setting [->(key, value) { value.replace("[MASKED]") if key == "password" }] do
            messages = instrument_sql(binds: [column.new("password")], type_casted_binds: [+"s3cret"])

            assert_equal({password: "[MASKED]"}, messages[0].payload[:binds])
          end
        end

        it "logs the mask of a filtered Array bind as a plain String" do
          filter_params_setting %i[tags] do
            messages = instrument_sql(binds: [column.new("tags")], type_casted_binds: [%w[a b]])
            value    = messages[0].payload[:binds][:tags]

            assert_equal "[FILTERED]", value
            assert_instance_of String, value
          end
        end

        it "keys a Symbol bind by its position" do
          messages = instrument_sql(binds: [:active], type_casted_binds: ["active"])

          assert_equal 1, messages.count, messages
          assert_equal({"$1": "active"}, messages[0].payload[:binds])
        end
      end
    end

    describe "async queries" do
      before do
        ActiveRecord::Base.asynchronous_queries_tracker.start_session
      end

      after do
        ActiveRecord::Base.asynchronous_queries_tracker.finalize_session
      end

      it "marks async queries with async: true" do
        expected_sql = 'SELECT COUNT(*) FROM "samples"'

        messages = semantic_logger_events do
          Sample.count
          Sample.async_count.value
        end

        assert_equal 2, messages.count, messages

        messages.each do |message|
          assert_semantic_logger_event(
            message,
            level:            :debug,
            name:             "ActiveRecord::Base",
            message:          "Sample Count",
            payload_includes: {sql: expected_sql}
          )
        end
        refute messages[0].payload.key?(:async)

        # messages[1] comes from async_count, but Rails only sets payload[:async]
        # when the background thread runs the query before .value is requested; otherwise
        # it falls back to running synchronously in the foreground. That race makes any
        # assertion on messages[1].payload[:async] flaky here. The subscriber's async
        # branch is covered deterministically by the "async metadata" tests below.
      end
    end

    describe "async metadata" do
      it "includes lock_wait for async queries" do
        messages = instrument_sql(async: true, lock_wait: 12.5)

        assert_equal 1, messages.count, messages
        assert_equal true, messages[0].payload[:async]
        assert_in_delta(12.5, messages[0].payload[:lock_wait])
      end

      it "omits async and lock_wait for synchronous queries" do
        messages = instrument_sql

        assert_equal 1, messages.count, messages
        refute messages[0].payload.key?(:async)
        refute messages[0].payload.key?(:lock_wait)
      end
    end

    describe "cached metadata" do
      it "sets cached: true when served from the query cache" do
        messages = instrument_sql(cached: true)

        assert_equal true, messages[0].payload[:cached]
      end

      it "omits cached when the query was not cached" do
        messages = instrument_sql(cached: false)

        refute messages[0].payload.key?(:cached)
      end
    end

    describe "strict loading violations" do
      let(:owner) do
        Class.new do
          def self.name
            "Article"
          end
        end
      end

      def instrument_violation(reflection, owner)
        semantic_logger_events do
          ActiveSupport::Notifications.instrument(
            "strict_loading_violation.active_record",
            owner: owner, reflection: reflection
          )
        end
      end

      it "logs a non-polymorphic violation with the associated class" do
        klass = Class.new do
          def self.name
            "Comment"
          end
        end
        reflection = Struct.new(:name, :klass) do
          def polymorphic?
            false
          end

          def strict_loading_violation_message(owner)
            "`#{owner}` is marked for strict_loading. " \
              "The #{klass} association named `:#{name}` cannot be lazily loaded."
          end
        end.new(:comments, klass)

        messages = instrument_violation(reflection, owner)

        assert_equal 1, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :warn,
          name:             "ActiveRecord::Base",
          payload_includes: {owner: "Article", name: :comments, class: "Comment"}
        )
        assert_includes messages[0].message, "strict_loading"
      end

      it "omits the class for polymorphic associations" do
        reflection = Struct.new(:name) do
          def polymorphic?
            true
          end

          def strict_loading_violation_message(owner)
            "`#{owner}` is marked for strict_loading."
          end
        end.new(:commentable)

        messages = instrument_violation(reflection, owner)

        assert_equal 1, messages.count, messages

        assert_equal "Article", messages[0].payload[:owner]
        assert_equal :commentable, messages[0].payload[:name]
        refute messages[0].payload.key?(:association)
        refute messages[0].payload.key?(:class)
      end

      let(:polymorphic) do
        Struct.new(:name) do
          def polymorphic?
            true
          end

          def strict_loading_violation_message(owner)
            "`#{owner}` is marked for strict_loading."
          end
        end.new(:commentable)
      end

      it "records where the violation happened whatever call_site_level and verbose_query_logs are" do
        subscriber      = RailsSemanticLogger::ActiveRecord::LogSubscriber
        cleaner         = subscriber.backtrace_cleaner
        call_site_level = SemanticLogger.call_site_level
        verbose         = ActiveRecord.verbose_query_logs
        subscriber.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new.tap do |c|
          c.remove_filters!
          c.add_silencer { |line| !line.start_with?("#{__FILE__}:") }
        end
        SemanticLogger.call_site_level  = nil
        ActiveRecord.verbose_query_logs = false
        line                            = __LINE__ + 2
        messages                        = semantic_logger_events do
          ActiveSupport::Notifications.instrument("strict_loading_violation.active_record",
                                                  owner: owner, reflection: polymorphic)
        end

        assert_equal [__FILE__, line], [messages[0].call_site&.path, messages[0].call_site&.line]
      ensure
        subscriber.backtrace_cleaner    = cleaner
        SemanticLogger.call_site_level  = call_site_level
        ActiveRecord.verbose_query_logs = verbose
      end

      it "listens for violations while the logger logs :warn" do
        subscriber = RailsSemanticLogger::ActiveRecord::LogSubscriber.new
        level      = ActiveRecord::Base.logger.level

        ActiveRecord::Base.logger.level = :warn

        refute subscriber.silenced?("strict_loading_violation.active_record")
        ActiveRecord::Base.logger.level = :error

        assert subscriber.silenced?("strict_loading_violation.active_record")
      ensure
        ActiveRecord::Base.logger.level = level
      end
    end

    describe ".backtrace_cleaner" do
      it "is the application's backtrace cleaner" do
        assert_same Rails.backtrace_cleaner, RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner
      end
    end

    describe "slow queries" do
      let(:subscriber) { RailsSemanticLogger::ActiveRecord::LogSubscriber }
      # Keeps only this file's frames, so that the call site is the line in this file that ran the
      # query.
      let(:cleaner) do
        ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
          cleaner.remove_filters!
          cleaner.add_silencer { |line| !line.start_with?("#{__FILE__}:") }
        end
      end

      # Call sites are off at :debug and verbose_query_logs is off, as they are in production, so that
      # only a slow query records where it ran.
      before do
        @backtrace_cleaner      = subscriber.backtrace_cleaner
        @call_site_level        = SemanticLogger.call_site_level
        @verbose_query_logs     = ActiveRecord.verbose_query_logs
        @logger_level           = ActiveRecord::Base.logger.level
        subscriber.backtrace_cleaner    = cleaner
        SemanticLogger.call_site_level  = :error
        ActiveRecord.verbose_query_logs = false
      end

      after do
        subscriber.slow_query_duration  = nil
        subscriber.slow_query_log_level = nil
        subscriber.backtrace_cleaner    = @backtrace_cleaner
        SemanticLogger.call_site_level  = @call_site_level
        ActiveRecord.verbose_query_logs = @verbose_query_logs
        ActiveRecord::Base.logger.level = @logger_level
      end

      it "logs a query that takes at least slow_query_duration at :warn, with where it ran" do
        subscriber.slow_query_duration = 0
        line                           = __LINE__ + 1
        messages                       = semantic_logger_events { Sample.first }

        assert_equal 1, messages.count, messages
        assert_equal :warn, messages[0].level
        assert_equal "Sample Load", messages[0].message
        assert_equal [__FILE__, line], [messages[0].call_site&.path, messages[0].call_site&.line]
      end

      it "logs a slow query while the logger does not log :debug, as in production" do
        subscriber.slow_query_duration  = 0
        ActiveRecord::Base.logger.level = :info
        messages                        = semantic_logger_events { Sample.first }

        assert_equal 1, messages.count, messages
        assert_equal :warn, messages[0].level
      end

      it "logs a query that is not slow at :debug, without where it ran" do
        subscriber.slow_query_duration = 1_000_000
        messages                       = semantic_logger_events { Sample.first }

        assert_equal 1, messages.count, messages
        assert_equal :debug, messages[0].level
        assert_nil messages[0].call_site
      end

      it "logs no query that is not slow while the logger does not log :debug" do
        subscriber.slow_query_duration  = 1_000_000
        ActiveRecord::Base.logger.level = :info

        assert_empty(semantic_logger_events { Sample.first })
      end

      it "logs a slow query at slow_query_log_level" do
        subscriber.slow_query_duration  = 0
        subscriber.slow_query_log_level = :info
        messages                        = semantic_logger_events { Sample.first }

        assert_equal :info, messages[0].level
      end

      it "listens for queries below :debug only while slow_query_duration is set" do
        ActiveRecord::Base.logger.level = :info

        assert subscriber.new.silenced?("sql.active_record")
        subscriber.slow_query_duration = 500

        refute subscriber.new.silenced?("sql.active_record")
      end

      it "takes an ActiveSupport::Duration in milliseconds" do
        subscriber.slow_query_duration = 0.5.seconds

        assert_in_delta 500.0, subscriber.slow_query_duration
      end

      it "refuses a duration that is not a number of milliseconds" do
        [-1, "500", Float::INFINITY].each do |duration|
          assert_raises(ArgumentError, duration.inspect) { subscriber.slow_query_duration = duration }
        end
      end

      it "refuses a level at or below :debug, or one that Semantic Logger does not know" do
        %i[debug trace bogus].each do |level|
          error = assert_raises(ArgumentError, level.inspect) { subscriber.slow_query_log_level = level }

          assert_includes error.message, "slow_query_log_level must be one of", level.inspect
        end
      end

      it "takes a level as Semantic Logger accepts one" do
        subscriber.slow_query_log_level = "error"

        assert_equal :error, subscriber.slow_query_log_level
      end

      it "goes back to its default level, :warn, for nil" do
        subscriber.slow_query_log_level = :error
        subscriber.slow_query_log_level = nil

        assert_equal :warn, subscriber.slow_query_log_level
      end
    end

    describe "verbose_query_logs" do
      # The application's cleaner has no silencers in these tests (see test_helper.rb), and none at all
      # when BACKTRACE is set. This one keeps only this file's frames, so that the call site is the line
      # in this file that ran the query.
      let(:cleaner) do
        ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
          cleaner.remove_filters!
          cleaner.add_silencer { |line| !line.start_with?("#{__FILE__}:") }
        end
      end

      # The call site's path and line.
      def call_site_of(message)
        [message.call_site&.path, message.call_site&.line]
      end

      # Call sites are off at :debug, as they are outside development, so that only
      # verbose_query_logs records them.
      before do
        @verbose_query_logs = ActiveRecord.verbose_query_logs
        @backtrace_cleaner  = RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner
        @call_site_level    = SemanticLogger.call_site_level
        RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner = cleaner
        ActiveRecord.verbose_query_logs                                    = true
        SemanticLogger.call_site_level                                     = :error
      end

      after do
        ActiveRecord.verbose_query_logs                                    = @verbose_query_logs
        RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner = @backtrace_cleaner
        SemanticLogger.call_site_level                                     = @call_site_level
      end

      it "records the code that ran the query as its call site, rather than a source in its payload" do
        line     = __LINE__ + 2
        messages = semantic_logger_events do
          Sample.first
        end

        assert_equal 1, messages.count, messages
        assert_equal [__FILE__, line], call_site_of(messages[0])
        refute messages[0].payload.key?(:source), messages[0].payload
      end

      it "records the code that triggered a strict loading violation as its call site" do
        reflection = Struct.new(:name) do
          def polymorphic?
            true
          end

          def strict_loading_violation_message(owner)
            "`#{owner}` is marked for strict_loading."
          end
        end.new(:commentable)
        owner = Class.new do
          def self.name
            "Article"
          end
        end

        line     = __LINE__ + 2
        messages = semantic_logger_events do
          ActiveSupport::Notifications.instrument("strict_loading_violation.active_record", owner:, reflection:)
        end

        assert_equal 1, messages.count, messages
        assert_equal [__FILE__, line], call_site_of(messages[0])
        refute messages[0].payload.key?(:source), messages[0].payload
      end

      it "records no call site when it is off" do
        ActiveRecord.verbose_query_logs = false

        messages = semantic_logger_events do
          Sample.first
        end

        assert_equal 1, messages.count, messages
        assert_nil messages[0].call_site
      end

      it "records no call site when the cleaner keeps no frame" do
        cleaner.add_silencer { true }

        messages = semantic_logger_events do
          Sample.first
        end

        assert_equal 1, messages.count, messages
        assert_nil messages[0].call_site
      end

      it "records the application file under Rails.root with Rails' backtrace cleaner" do
        skip "Rails does not clean backtraces when BACKTRACE is set" if ENV["BACKTRACE"]

        RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner = Rails::BacktraceCleaner.new
        path     = "#{Rails.root}/app/models/probe.rb"
        messages = semantic_logger_events do
          eval("Sample.first", binding, path, 7) # rubocop:disable Style/EvalWithLocation
        end

        assert_equal 1, messages.count, messages
        assert_equal [path, 7], call_site_of(messages[0])
      end
    end
  end
end
