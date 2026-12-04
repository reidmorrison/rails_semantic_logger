require_relative "../test_helper"

module Metrics
  class ActiveRecordTest < Minitest::Test
    describe RailsSemanticLogger::Metrics::ActiveRecord do
      it "records through the logger of Active Record, whose name is the meter" do
        assert_equal "ActiveRecord::Base", RailsSemanticLogger::Metrics::ActiveRecord.logger.name
      end

      def db_metrics(metrics)
        metrics.select { |metric| metric.name == "db.client.operation.duration" }
      end

      it "records a query with the system, database and summary, and without an operation" do
        metrics = db_metrics(semantic_logger_metrics { Sample.where(name: "x").to_a })

        metric = assert_metric(metrics, name: "db.client.operation.duration", kind: :histogram, unit: "s")

        assert_equal "sqlite", metric.dimensions["db.system.name"]
        assert_equal "Sample Load", metric.dimensions["db.query.summary"]
        refute metric.dimensions.key?("db.operation.name")
        assert_equal "test", metric.dimensions["db.namespace"]
        refute metric.dimensions.key?("rails.active_record.query.name")
      end

      describe "strict loading violations" do
        # As Active Record's own, so that the log subscriber, which also listens for the event, logs it.
        let(:reflection) do
          Struct.new(:name) do
            def polymorphic?
              true
            end

            def strict_loading_violation_message(owner)
              "`#{owner}` is marked for strict_loading."
            end
          end.new(:comments)
        end

        def violation_metrics(owner)
          semantic_logger_metrics do
            ActiveSupport::Notifications.instrument("strict_loading_violation.active_record", owner:, reflection:)
          end
        end

        it "counts a violation by the model and its association" do
          owner  = Class.new { def self.name = "Article" }
          metric = assert_metric(violation_metrics(owner),
                                 name: "rails.active_record.strict_loading_violations", kind: :counter,
                                 unit: "{violation}")

          assert_equal({"rails.active_record.association" => "comments", "rails.active_record.model" => "Article"},
                       metric.dimensions)
        end

        it "counts a violation of an anonymous model without the model" do
          metric = assert_metric(violation_metrics(Class.new),
                                 name: "rails.active_record.strict_loading_violations", kind: :counter)

          assert_equal({"rails.active_record.association" => "comments"}, metric.dimensions)
        end
      end

      describe "transactions" do
        def transaction_metrics(&block)
          semantic_logger_metrics(&block).select { |metric| metric.name == "rails.active_record.transaction.duration" }
        end

        def outcomes(metrics)
          metrics.map { |metric| metric.dimensions["rails.active_record.transaction.outcome"] }
        end

        it "records a transaction rolled back, with the database's system and namespace" do
          metrics = transaction_metrics do
            Sample.transaction do
              Sample.create!(name: "rolled back")
              raise ActiveRecord::Rollback
            end
          end

          assert_metric(metrics, name: "rails.active_record.transaction.duration", kind: :histogram, unit: "s",
                                 value: Float,
                                 dimensions: {"db.system.name" => "sqlite", "db.namespace" => "test",
                                              "rails.active_record.transaction.outcome" => "rollback"})
        end

        it "records a transaction committed, as a nested one that a savepoint holds" do
          # Rolled back, as the database is checked in.
          metrics = transaction_metrics do
            Sample.transaction do
              Sample.create!(name: "outer")
              Sample.transaction(requires_new: true) { Sample.create!(name: "committed") }
              raise ActiveRecord::Rollback
            end
          end

          assert_equal %w[commit rollback], outcomes(metrics)
        end

        it "records no transaction that never reached the database" do
          assert_empty(transaction_metrics { Sample.transaction { nil } })
        end

        it "records a transaction without the database when the event names no connection" do
          subscriber = RailsSemanticLogger::Metrics::ActiveRecord.new
          event      = ActiveSupport::Notifications::Event.new("transaction.active_record", 1.second.ago, Time.zone.now,
                                                               "1", {outcome: :restart})
          metrics    = semantic_logger_metrics { subscriber.transaction(event) }

          assert_metric(metrics, name:       "rails.active_record.transaction.duration",
                                 dimensions: {"rails.active_record.transaction.outcome" => "restart"})
        end
      end

      it "leaves out queries served from the query cache" do
        metrics = semantic_logger_metrics do
          Sample.cache do
            Sample.where(name: "x").to_a
            Sample.where(name: "x").to_a
          end
        end

        assert_equal 1, db_metrics(metrics).size, metrics.map(&:to_h)
      end

      it "records a query whose SQL is not valid UTF-8, without a summary" do
        sql = "SELECT * FROM samples WHERE name = '\xff'".dup.force_encoding("UTF-8")

        metrics = db_metrics(semantic_logger_metrics { Sample.connection.select_all(sql) })

        refute assert_metric(metrics, name: "db.client.operation.duration").dimensions.key?("db.query.summary")
      end

      it "records the error.type of a query that failed" do
        metrics = semantic_logger_metrics do
          assert_raises(ActiveRecord::StatementInvalid) { Sample.connection.select_all("SELECT * FROM missing_table") }
        end

        metric = assert_metric(db_metrics(metrics), name: "db.client.operation.duration")

        assert_equal "ActiveRecord::StatementInvalid", metric.dimensions["error.type"]
      end

      it "records a query that raised an exception of an anonymous class as _OTHER" do
        subscriber = RailsSemanticLogger::Metrics::ActiveRecord.new
        payload    = {sql: "SELECT 1", exception: [nil, "boom"], exception_object: Class.new(StandardError).new}

        assert_equal "_OTHER", subscriber.send(:dimensions, payload)["error.type"]
      end

      describe "query summary" do
        let(:subscriber) { RailsSemanticLogger::Metrics::ActiveRecord.new }

        def query_summary(name) = subscriber.send(:query_summary, name)

        it "is the name that Rails gives a query" do
          ["Article Load", "Article Eager Load", "Admin::User Count", "Article Update All", "Article Exists?",
           "Article Bulk Upsert", "TRANSACTION"].each do |name|
            assert_equal name, query_summary(name)
          end
        end

        it "is nil for a query without a name of its own" do
          [nil, "", "SQL", :load].each { |name| assert_nil query_summary(name) }
        end

        it "is nil for a name that the application gave, which can hold changing or sensitive values" do
          ["Monthly report", "Report for a@b.com", "User 42 Load", "Article Load 42", "article Load", "Article",
           "Article Load\n", "Article Load \xff"].each { |name| assert_nil query_summary(name) }
        end

        it "is nil for an anonymous model, whose name holds its address" do
          assert_nil query_summary("#{Class.new} Create")
        end
      end

      it "records the summary of the queries of a model" do
        # Rolled back, as the database is checked in.
        metrics = semantic_logger_metrics do
          Sample.transaction do
            sample = Sample.create!(name: "summary")
            sample.update!(name: "changed")
            Sample.where(name: "none").update_all(name: "other")
            Sample.where(name: "none").to_a
            Sample.where(name: "none").pluck(:name)
            Sample.where(name: "none").ids
            Sample.exists?(name: "none")
            Sample.count
            Sample.sum(:id)
            Sample.average(:id)
            Sample.minimum(:id)
            Sample.maximum(:id)
            Sample.insert_all([{name: "a"}])
            Sample.insert_all([{name: "a"}, {name: "b"}])
            Sample.upsert_all([{id: sample.id, name: "a"}])
            Sample.upsert_all([{id: sample.id, name: "a"}, {id: sample.id + 1, name: "b"}])
            sample.destroy!
            Sample.where(name: %w[a b]).delete_all
            raise ActiveRecord::Rollback
          end
        end
        summaries = db_metrics(metrics).filter_map { |metric| metric.dimensions["db.query.summary"] }
        expected  = ["Average", "Bulk Insert", "Bulk Upsert", "Count", "Create", "Delete All", "Destroy", "Exists?",
                     "Insert", "Load", "Maximum", "Minimum", "Pluck", "Sum", "Update", "Update All", "Upsert"]
        # Rails 8.2 names the query of ids "Pluck".
        expected << "Ids" if ActiveRecord.version < Gem::Version.new("8.2.0.alpha")

        assert_equal (expected.map { |operation| "Sample #{operation}" } + ["TRANSACTION"]).sort, summaries.uniq.sort
      end
    end
  end
end
