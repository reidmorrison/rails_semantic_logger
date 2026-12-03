require_relative "test_helper"

class ActiveStorageTest < Minitest::Test
  describe "ActiveStorage" do
    let(:root) { Dir.mktmpdir("rails_semantic_logger_active_storage") }
    let(:service) { ActiveStorage::Service.configure(:local, local: {service: "Disk", root: root}) }
    let(:key) { "a1b2c3" }
    let(:subscriber) { RailsSemanticLogger::ActiveStorage::LogSubscriber.new }

    after { FileUtils.rm_rf(root) }

    def storage_events(&)
      semantic_logger_events(klass: ActiveStorage, &)
    end

    def event(name, payload)
      ActiveSupport::Notifications::Event.new(
        "#{name}.active_storage", 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload
      )
    end

    it "gives Active Storage a logger of its own name" do
      assert_kind_of SemanticLogger::Logger, ActiveStorage.logger
      assert_equal "ActiveStorage", ActiveStorage.logger.name
    end

    it "replaces Rails' own log subscriber" do
      subscribers = ActiveSupport::LogSubscriber.subscribers

      assert(subscribers.any?(RailsSemanticLogger::ActiveStorage::LogSubscriber))
      refute(subscribers.any?(ActiveStorage::LogSubscriber))
    end

    describe "a Disk service" do
      it "logs an upload with its key and checksum" do
        checksum = OpenSSL::Digest::MD5.base64digest("Hello")
        events   = storage_events { service.upload(key, StringIO.new("Hello"), checksum: checksum) }

        assert_equal 1, events.count, events
        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Uploaded file",
          payload: {
            event_name: "service_upload.active_storage",
            service:    "Disk",
            key:        key,
            checksum:   checksum
          }
        )
        assert_kind_of Float, events.first.duration
      end

      it "logs an upload without a checksum without one" do
        events = storage_events { service.upload(key, StringIO.new("Hello")) }

        assert_semantic_logger_event(
          events.first,
          message: "Uploaded file",
          payload: {event_name: "service_upload.active_storage", service: "Disk", key: key}
        )
      end

      it "logs a download" do
        service.upload(key, StringIO.new("Hello"))
        events = storage_events { service.download(key) }

        assert_equal 1, events.count, events
        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Downloaded file",
          payload: {event_name: "service_download.active_storage", service: "Disk", key: key}
        )
      end

      it "logs a download of a file that is not stored as a failure, with its exception" do
        events = storage_events do
          assert_raises(ActiveStorage::FileNotFoundError) { service.download(key) }
        end

        assert_equal 1, events.count, events
        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Failed to download file",
          payload: {event_name: "service_download.active_storage", service: "Disk", key: key}
        )
        assert_kind_of ActiveStorage::FileNotFoundError, events.first.exception
      end

      it "logs a streamed download as a download, named by its event" do
        service.upload(key, StringIO.new("Hello"))
        events = storage_events { service.download(key) { |_chunk| nil } }

        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Downloaded file",
          payload: {event_name: "service_streaming_download.active_storage", service: "Disk", key: key}
        )
      end

      it "logs a delete" do
        service.upload(key, StringIO.new("Hello"))
        events = storage_events { service.delete(key) }

        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Deleted file",
          payload: {event_name: "service_delete.active_storage", service: "Disk", key: key}
        )
      end

      it "logs a delete by prefix with its prefix" do
        events = storage_events { service.delete_prefixed("variants/a1/") }

        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Deleted files by key prefix",
          payload: {event_name: "service_delete_prefixed.active_storage", service: "Disk", prefix: "variants/a1/"}
        )
      end

      it "logs whether a file exists at debug, keeping false" do
        events = storage_events { service.exist?(key) }

        assert_semantic_logger_event(
          events.first,
          level:   :debug,
          message: "Checked if file exists",
          payload: {event_name: "service_exist.active_storage", service: "Disk", key: key, exist: false}
        )

        service.upload(key, StringIO.new("Hello"))
        events = storage_events { service.exist?(key) }

        assert_semantic_logger_event(events.first, payload_includes: {exist: true})
      end
    end

    describe "events instrumented directly" do
      it "logs a generated URL at debug" do
        url    = "https://example.com/rails/active_storage/disk/abc/file.txt"
        events = storage_events { subscriber.service_url(event("service_url", service: "Disk", key: key, url: url)) }

        assert_semantic_logger_event(
          events.first,
          level:   :debug,
          message: "Generated URL for file",
          payload: {event_name: "service_url.active_storage", service: "Disk", key: key, url: url}
        )
      end

      it "logs a mirror at debug with its checksum" do
        events = storage_events do
          subscriber.service_mirror(event("service_mirror", service: "Mirror", key: key, checksum: "abc=="))
        end

        assert_semantic_logger_event(
          events.first,
          level:   :debug,
          message: "Mirrored file",
          payload: {event_name: "service_mirror.active_storage", service: "Mirror", key: key, checksum: "abc=="}
        )
      end

      it "logs a preview" do
        events = storage_events { subscriber.preview(event("preview", service: "Disk", key: key)) }

        assert_semantic_logger_event(
          events.first,
          level:   :info,
          message: "Previewed file",
          payload: {event_name: "preview.active_storage", service: "Disk", key: key}
        )
      end

      {
        "service_upload"             => [:info, "Failed to upload file"],
        "service_download"           => [:info, "Failed to download file"],
        "service_streaming_download" => [:info, "Download of file interrupted"],
        "preview"                    => [:info, "Failed to preview file"],
        "service_delete"             => [:info, "Failed to delete file"],
        "service_delete_prefixed"    => [:info, "Failed to delete files by key prefix"],
        "service_exist"              => [:debug, "Failed to check if file exists"],
        "service_url"                => [:debug, "Failed to generate URL for file"],
        "service_mirror"             => [:debug, "Failed to mirror file"]
      }.each_pair do |name, (level, message)|
        it "logs a #{name} that raised at its level, with the exception" do
          error  = IOError.new("broken")
          events = storage_events do
            subscriber.public_send(name, event(name, service: "Disk", key: key, exception_object: error))
          end

          assert_semantic_logger_event(events.first, level: level, message: message)
          assert_same error, events.first.exception
        end
      end

      it "logs the event's duration as the entry's" do
        events = storage_events { subscriber.service_delete(event("service_delete", service: "Disk", key: key)) }

        assert_in_delta 5000, events.first.duration, 100
      end

      it "logs nothing below the event's level" do
        logger = SemanticLogger::Logger.new("ActiveStorage", :info)

        ActiveStorage.stub(:logger, logger) do
          events = semantic_logger_events do
            subscriber.service_exist(event("service_exist", service: "Disk", key: key, exist: true))
            subscriber.service_upload(event("service_upload", service: "Disk", key: key))
          end

          assert_equal ["Uploaded file"], events.map(&:message)
        end
      end
    end
  end
end
