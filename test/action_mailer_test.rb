require_relative "test_helper"

class ActionMailerTest < Minitest::Test
  class MyMailer < ActionMailer::Base
    def some_email(opts)
      mail(to: opts[:to], from: opts[:from], subject: opts[:subject], body: "Hello")
    end
  end

  class DeliveryError < StandardError
  end

  # A delivery method whose every delivery fails, as when the mail server refuses the mail.
  class FailingDelivery
    def initialize(_settings)
    end

    def deliver!(_mail)
      raise DeliveryError, "Mail server busy"
    end
  end

  class FailingMailer < ActionMailer::Base
    self.delivery_method       = FailingDelivery
    self.raise_delivery_errors = true

    def note
      mail(to: "to@example.com", from: "from@example.com", cc: "cc@example.com", bcc: "bcc@example.com",
           subject: "Secret plans", body: "Hello")
    end
  end

  describe "ActionMailer" do
    describe "#deliver" do
      it "sets the ActionMailer logger" do
        assert_kind_of SemanticLogger::Logger, MyMailer.logger
      end

      it "sends the email" do
        MyMailer.some_email(to: "test@test.com", from: "test@test.com", subject: "test").deliver_now
      end

      it "writes log messages" do
        messages = semantic_logger_events do
          MyMailer.some_email(to: "test@test.com", from: "test@test.com", subject: "test").deliver_now
        end

        assert_equal 2, messages.count, messages

        assert_semantic_logger_event(
          messages[0],
          level:            :debug,
          name:             "ActionMailer::Base",
          message_includes: "ActionMailerTest::MyMailer#some_email: processed outbound mail",
          payload_includes: {
            event_name: "process.action_mailer",
            mailer:     "ActionMailerTest::MyMailer",
            action:     :some_email
          }
        )

        assert_semantic_logger_event(
          messages[1],
          level:            :info,
          name:             "ActionMailer::Base",
          message_includes: "Delivered mail",
          payload_includes: {
            event_name:         "deliver.action_mailer",
            mailer:             "ActionMailerTest::MyMailer",
            perform_deliveries: true,
            subject:            "test",
            to:                 ["test@test.com"],
            from:               ["test@test.com"]
          }
        )
      end
    end

    describe "log-level gating and branches" do
      let(:subscriber) { RailsSemanticLogger::ActionMailer::LogSubscriber.new }

      def deliver_event(payload)
        ActiveSupport::Notifications::Event.new(
          "deliver.action_mailer", 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload
        )
      end

      def process_event(payload)
        ActiveSupport::Notifications::Event.new(
          "process.action_mailer", 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload
        )
      end

      describe "#deliver" do
        it "logs delivered mail at info level" do
          event = deliver_event(message_id: "<abc@mail>", perform_deliveries: true)

          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.deliver(event) }

          assert_equal 1, events.count, events
          assert_semantic_logger_event(
            events.first,
            level:            :info,
            message:          "Delivered mail",
            metric:           :nil,
            payload_includes: {message_id: "<abc@mail>"}
          )
          assert_in_delta 5000, events.first.duration, 100
          refute events.first.payload.key?(:duration), events.first.payload
        end

        it "logs skipped delivery when perform_deliveries is false" do
          event = deliver_event(message_id: "<abc@mail>", perform_deliveries: false)

          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.deliver(event) }

          assert_equal 1, events.count, events
          assert_semantic_logger_event(
            events.first,
            level:            :info,
            message:          "Skipped delivery of mail as `perform_deliveries` is false",
            payload_includes: {message_id: "<abc@mail>", perform_deliveries: false}
          )
          assert_in_delta 5000, events.first.duration, 100
          refute events.first.payload.key?(:duration), events.first.payload
        end

        it "logs an error when delivery raises" do
          exception = StandardError.new("boom")
          event     = deliver_event(message_id: "<abc@mail>", exception_object: exception)

          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.deliver(event) }

          assert_equal 1, events.count, events
          assert_semantic_logger_event(
            events.first,
            level:            :error,
            message:          "Error delivering mail",
            exception:        exception,
            metric:           :nil,
            payload_includes: {message_id: "<abc@mail>"}
          )
          assert_in_delta 5000, events.first.duration, 100
          refute events.first.payload.key?(:duration), events.first.payload
        end

        # A real delivery, whose delivery method raises, reported through ActiveSupport::Notifications.
        describe "that failed" do
          # Delivers FailingMailer's mail while Action Mailer's logger logs at the level, and returns
          # the entry of its failed delivery.
          def failed_delivery_at(level)
            logger = SemanticLogger::Test::CaptureLogEvents.new(level: level)

            ActionMailer::Base.stub(:logger, logger) do
              assert_raises(DeliveryError) { FailingMailer.note.deliver_now }
            end
            entry = logger.events.find { |event| event.message == "Error delivering mail" }

            assert entry, "No failed delivery in #{logger.events.map(&:message)}"
            entry
          end

          it "names the mail by its message id alone while the logger logs above debug" do
            entry = failed_delivery_at(:info)

            assert_semantic_logger_event(
              entry,
              level:              :error,
              exception_includes: {message: "Mail server busy"}
            )
            assert_kind_of DeliveryError, entry.exception
            assert_kind_of Float, entry.duration
            assert_equal %i[event_name mailer message_id perform_deliveries], entry.payload.keys
            assert_equal "ActionMailerTest::FailingMailer", entry.payload[:mailer]
            refute_match(/Secret plans|example\.com/, entry.payload.inspect)
          end

          it "logs the mail's subject, addresses, date and the encoded mail while the logger logs at debug" do
            entry = failed_delivery_at(:debug)

            assert_semantic_logger_event(
              entry,
              level:            :error,
              payload_includes: {
                subject: "Secret plans",
                to:      ["to@example.com"],
                from:    ["from@example.com"],
                cc:      ["cc@example.com"],
                bcc:     ["bcc@example.com"]
              }
            )
            assert_kind_of Time, entry.payload[:date]
            assert_includes entry.payload[:mail], "Subject: Secret plans"
          end
        end

        it "includes the encoded mail of a failed delivery while the logger logs at debug" do
          error  = StandardError.new("boom")
          event  = deliver_event(message_id: "<abc@mail>", exception_object: error, mail: "To: a@b.c")
          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.deliver(event) }

          assert_equal "To: a@b.c", events.first.payload[:mail]
        end

        it "includes the encoded mail in the payload" do
          encoded = "To: test@test.com\r\nSubject: test\r\n\r\nHello"
          event   = deliver_event(message_id: "<abc@mail>", perform_deliveries: true, mail: encoded)

          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.deliver(event) }

          assert_equal encoded, events.first.payload[:mail]
        end

        it "does not log a delivery when the logger level is above debug" do
          logger = SemanticLogger::Test::CaptureLogEvents.new(level: :info)
          event  = deliver_event(message_id: "<abc@mail>", perform_deliveries: true)

          ActionMailer::Base.stub(:logger, logger) { subscriber.deliver(event) }

          assert_empty logger.events
        end
      end

      describe "#process" do
        it "logs processed outbound mail at debug level" do
          event = process_event(mailer: "MyMailer", action: :some_email)

          events = semantic_logger_events(klass: ActionMailer::Base) { subscriber.process(event) }

          assert_equal 1, events.count, events
          assert_semantic_logger_event(
            events.first,
            level:   :debug,
            message: "MyMailer#some_email: processed outbound mail"
          )
          assert_in_delta 5000, events.first.duration, 100
          assert_kind_of Float, events.first.payload[:gc_time]
          # No Action Mailer log entry carries a metric: Metrics::ActionMailer records them.
          assert_nil events.first.metric
        end

        it "is silenced when the logger level is above debug" do
          logger = SemanticLogger::Test::CaptureLogEvents.new(level: :info)
          event  = process_event(mailer: "MyMailer", action: :some_email)

          ActionMailer::Base.stub(:logger, logger) { subscriber.process(event) }

          assert_empty logger.events
        end
      end
    end

    describe "Logging::LogSubscriber" do
      let(:subscriber) { RailsSemanticLogger::ActionMailer::LogSubscriber.new }

      let(:event) do
        ActiveSupport::Notifications::Event.new(event_name, 5.seconds.ago, Time.zone.now, SecureRandom.uuid, payload)
      end

      let(:payload) do
        {
          mailer: "MyMailer",
          action: :some_email
        }
      end

      let(:event_name) { "deliver.action_mailer" }

      let(:mailer) do
        MyMailer.some_email(to: "test@test.com", from: "test@test.com", subject: "test")
      end

      {deliver: "deliver.action_mailer", process: "process.action_mailer"}.each do |method, name|
        describe "##{method}" do
          let(:event_name) { name }

          it "logs an entry with the event's fields" do
            messages = semantic_logger_events { subscriber.public_send(method, event) }

            assert_equal 1, messages.count, messages
            assert_semantic_logger_event(
              messages[0],
              name:             "ActionMailer::Base",
              payload_includes: {event_name: name, mailer: "MyMailer", action: :some_email}
            )
          end
        end
      end

      describe "ActionMailer::LogSubscriber::EventFormatter" do
        let(:formatter) do
          RailsSemanticLogger::ActionMailer::LogSubscriber::EventFormatter.new(event: event)
        end

        let(:event_name) { "deliver.action_mailer" }

        describe "#payload" do
          specify do
            assert_equal("deliver.action_mailer", formatter.payload[:event_name])
            assert_equal("MyMailer", formatter.payload[:mailer])
            assert_equal(:some_email, formatter.payload[:action])
            refute_includes formatter.payload, :duration
          end
        end

        describe "without details" do
          let(:payload) do
            {
              mailer:             "MyMailer",
              message_id:         "<abc@mail>",
              perform_deliveries: true,
              subject:            "Secret plans",
              to:                 ["to@example.com"],
              from:               ["from@example.com"],
              cc:                 ["cc@example.com"],
              bcc:                ["bcc@example.com"],
              date:               Time.utc(2026, 6, 25, 12, 0, 0),
              mail:               "To: to@example.com"
            }
          end

          it "has only the fields that name the mail and its delivery" do
            assert_equal(
              {
                event_name:         "deliver.action_mailer",
                mailer:             "MyMailer",
                message_id:         "<abc@mail>",
                perform_deliveries: true
              },
              formatter.payload(details: false)
            )
          end

          it "has the mail's subject, addresses, date and encoded mail with them" do
            assert_equal(
              %i[event_name mailer message_id perform_deliveries subject to from bcc cc date mail],
              formatter.payload.keys
            )
          end
        end

        # Rails' process event names only the mailer, the action and its arguments, which Rails never
        # logs.
        describe "of a process event" do
          let(:event_name) { "process.action_mailer" }
          let(:payload) { {mailer: "MyMailer", action: :some_email, args: [42]} }

          it "has only the fields that the event has, without the arguments" do
            assert_equal %i[event_name mailer action], formatter.payload.keys
          end
        end

        describe "date" do
          it "is nil when the payload has no date" do
            assert_nil formatter.payload[:date]
          end

          describe "with a time-like date" do
            let(:payload) { {mailer: "MyMailer", date: Time.utc(2026, 6, 25, 12, 0, 0)} }

            it "is converted to a UTC time" do
              assert_equal Time.utc(2026, 6, 25, 12, 0, 0), formatter.payload[:date]
              assert_equal "UTC", formatter.payload[:date].zone
            end
          end
        end
      end
    end
  end
end
