require_relative "../test_helper"

module Metrics
  class ActiveStorageTest < Minitest::Test
    describe RailsSemanticLogger::Metrics::ActiveStorage do
      let(:root) { Dir.mktmpdir("rails_semantic_logger_active_storage_metrics") }
      let(:service) { ActiveStorage::Service.configure(:local, local: {service: "Disk", root: root}) }
      let(:metric_name) { RailsSemanticLogger::Metrics::ActiveStorage::NAME }

      after { FileUtils.rm_rf(root) }

      def storage_metrics(&)
        semantic_logger_metrics(&).select { |metric| metric.name == metric_name }
      end

      def operations(metrics)
        metrics.map { |metric| metric.dimensions["rails.active_storage.operation.name"] }
      end

      it "records through Active Storage's logger, whose name is the meter" do
        assert_same ::ActiveStorage.logger, RailsSemanticLogger::Metrics::ActiveStorage.logger
        assert_equal "ActiveStorage", RailsSemanticLogger::Metrics::ActiveStorage.logger.name
      end

      it "records each operation of a Disk service, by operation and service" do
        metrics = storage_metrics do
          service.upload("a1b2c3", StringIO.new("Hello"))
          service.exist?("a1b2c3")
          service.download("a1b2c3")
          service.download("a1b2c3") { |_chunk| nil }
          service.download_chunk("a1b2c3", 0..1)
          service.delete("a1b2c3")
          service.delete_prefixed("variants/")
        end

        assert_equal %w[upload exist download streaming_download download_chunk delete delete_prefixed],
                     operations(metrics)
        assert_metric(
          metrics,
          name:       metric_name,
          kind:       :histogram,
          unit:       "s",
          dimensions: {
            "rails.active_storage.operation.name" => "upload",
            "rails.active_storage.service"        => "Disk"
          }
        )
      end

      it "records neither the key, the prefix, nor the URL" do
        metrics = storage_metrics do
          service.upload("a1b2c3", StringIO.new("Hello"))
          service.delete_prefixed("variants/")
        end

        metrics.each do |metric|
          assert_equal %w[rails.active_storage.operation.name rails.active_storage.service], metric.dimensions.keys.sort
        end
      end

      it "records the class of the exception that an operation raised" do
        metrics = storage_metrics do
          assert_raises(ActiveStorage::FileNotFoundError) { service.download("missing") }
        end

        assert_metric(metrics, name: metric_name, dimensions: {
                        "rails.active_storage.operation.name" => "download",
                        "rails.active_storage.service"        => "Disk",
                        "error.type"                          => "ActiveStorage::FileNotFoundError"
                      })
      end

      it "records a URL and a mirror, instrumented directly" do
        metrics = storage_metrics do
          ActiveSupport::Notifications.instrument("service_url.active_storage", service: "S3", key: "k", url: "u")
          ActiveSupport::Notifications.instrument("service_mirror.active_storage", service: "Mirror", key: "k")
        end

        assert_metric(metrics, name: metric_name, dimensions: {
                        "rails.active_storage.operation.name" => "url",
                        "rails.active_storage.service"        => "S3"
                      })
        assert_metric(metrics, name: metric_name, dimensions: {
                        "rails.active_storage.operation.name" => "mirror",
                        "rails.active_storage.service"        => "Mirror"
                      })
      end

      it "does not record a preview, an analysis, or a transformation" do
        metrics = semantic_logger_metrics do
          ActiveSupport::Notifications.instrument("preview.active_storage", service: "Disk", key: "k")
          ActiveSupport::Notifications.instrument("analyze.active_storage", analyzer: "vips")
          ActiveSupport::Notifications.instrument("transform.active_storage")
        end

        assert_empty(metrics.select { |metric| metric.name.start_with?("rails.active_storage.") })
      end
    end
  end
end
