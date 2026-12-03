require_relative "test_helper"

class ActionCableTest < Minitest::Test
  # Subscribes and broadcasts at once, in the calling thread, rather than through Action Cable's event
  # loop and a subscription adapter.
  class InlinePubSub
    attr_reader :broadcasts

    def initialize
      @broadcasts = []
    end

    def post(task = nil, &block)
      (task || block).call
    end

    def subscribe(_broadcasting, _handler, on_success = nil)
      on_success&.call
    end

    def unsubscribe(_broadcasting, _handler)
    end

    def broadcast(broadcasting, message)
      broadcasts << [broadcasting, message]
    end
  end

  class IdentifiedConnection < ActionCable::Connection::Base
    identified_by :current_user
  end

  describe "Action Cable" do
    let(:pubsub) { InlinePubSub.new }

    # Runs the block with Action Cable's server using the inline event loop and subscription adapter.
    def inline_server(&block)
      ActionCable.server.stub(:pubsub, pubsub) do
        ActionCable.server.stub(:event_loop, pubsub, &block)
      end
    end

    def cable_events(&block)
      semantic_logger_events(&block).select { |event| event.name == "ActionCable" }
    end

    def rack_env(env = {})
      Rack::MockRequest.env_for("/cable", {"REMOTE_ADDR" => "10.0.0.1"}.merge(env))
    end

    def owns_socket?
      RailsSemanticLogger::ActionCable::Logging.connection_owns_socket?
    end

    # The object that handles the request: the connection up to Rails 8.1, its socket from Rails 8.2.
    def request_handler(env = rack_env)
      if owns_socket?
        ApplicationCable::Connection.new(ActionCable.server, env)
      else
        ActionCable::Server::Socket.new(ActionCable.server, env)
      end
    end

    # A connection to the server, whose transmissions are kept rather than sent.
    def connection(klass = ApplicationCable::Connection)
      skip "Rails 8.2 moved the WebSocket to ActionCable::Server::Socket" unless owns_socket?

      conn = klass.new(ActionCable.server, rack_env)
      conn.define_singleton_method(:transmissions) { @transmissions ||= [] }
      conn.define_singleton_method(:transmit) { |message| transmissions << message }
      conn.define_singleton_method(:close) { |**| nil }
      conn
    end

    def identifier(params = {})
      {channel: "ChatChannel", room: "1"}.merge(params).to_json
    end

    def refute_secret(events)
      events.each { |event| refute_match(/secret/, "#{event.message} #{event.payload.inspect}") }
    end

    describe "a request" do
      it "logs its start, its failure to upgrade, and its end, with their values in the payload" do
        handler = request_handler
        events  = cable_events { handler.process }

        assert_equal 3, events.size, events.map(&:message)
        assert_semantic_logger_event(
          events[0],
          level:   :info,
          message: "Started",
          payload: {method: "GET", path: "/cable", websocket: false, ip: "10.0.0.1"}
        )
        assert_semantic_logger_event(
          events[1],
          level:   :error,
          message: "Failed to upgrade to WebSocket",
          payload: {method: "GET"}
        )
        assert_semantic_logger_event(
          events[2],
          level:   :info,
          message: "Finished",
          payload: {method: "GET", path: "/cable", websocket: false, ip: "10.0.0.1"}
        )
        assert_kind_of Float, events[2].duration if owns_socket?
      end

      it "logs the upgrade to a WebSocket with the headers it depends on" do
        handler = request_handler(rack_env("HTTP_CONNECTION" => "Upgrade", "HTTP_UPGRADE" => "websocket"))

        assert_equal(
          {
            message: "Successfully upgraded to WebSocket",
            payload: {method: "GET", http_connection: "Upgrade", http_upgrade: "websocket"}
          },
          handler.send(:successful_request_message)
        )
      end

      it "filters the path" do
        handler = request_handler(rack_env.merge("QUERY_STRING" => "password=secret"))
        events  = cable_events { handler.process }

        assert_equal "/cable?password=[FILTERED]", events.first.payload[:path]
      end

      it "logs a WebSocket error with the error in the payload" do
        events = cable_events { request_handler.on_error("Invalid frame") }

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "WebSocket error occurred",
          payload: {error: "Invalid frame"}
        )
      end

      it "tags its entries with the connection's log tags" do
        ActionCable.server.config.stub(:log_tags, ["Cable", lambda(&:ip)]) do
          handler = request_handler
          events  = cable_events { handler.process }

          assert_equal %w[Cable 10.0.0.1], events.first.tags
        end
      end
    end

    describe "a request's origin" do
      def allow?(conn)
        config = ActionCable.server.config
        config.stub(:disable_request_forgery_protection, false) do
          config.stub(:allow_same_origin_as_host, false) do
            config.stub(:allowed_request_origins, ["https://example.com"]) { conn.send(:allow_request_origin?) }
          end
        end
      end

      it "logs an origin that is not allowed, once" do
        conn = connection
        conn.env["HTTP_ORIGIN"] = "https://evil.example.com"
        nil
        allowed = nil
        events = cable_events { allowed = allow?(conn) }

        refute allowed
        assert_equal 1, events.size, events.map(&:message)
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "Request origin not allowed",
          payload: {origin: "https://evil.example.com"}
        )
      end

      it "logs nothing for an allowed origin, and keeps the connection's logger" do
        conn   = connection
        logger = conn.logger
        conn.env["HTTP_ORIGIN"] = "https://example.com"
        allowed = nil
        events  = cable_events { allowed = allow?(conn) }

        assert allowed
        assert_empty events
        assert_same logger, conn.logger
      end
    end

    describe "a message after the WebSocket closed" do
      it "logs its command and subscription, not its data" do
        conn    = connection
        message = {command: "message", identifier: identifier, data: {password: "secret"}.to_json}.to_json
        events  = cable_events { conn.dispatch_websocket_message(message) }

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "Ignoring message processed after the WebSocket was closed",
          payload: {command: "message", identifier: {"channel" => "ChatChannel", "room" => "1"}}
        )
        refute_secret(events)
      end

      it "logs a message that is not JSON without it" do
        events = cable_events { connection.dispatch_websocket_message("secret") }

        assert_semantic_logger_event(
          events.first,
          message: "Ignoring message processed after the WebSocket was closed",
          payload: {}
        )
      end
    end

    describe "the internal channel" do
      it "logs the registered and removed connection with its identifier in the payload" do
        conn              = connection(IdentifiedConnection)
        conn.current_user = "alice"
        events            = cable_events do
          inline_server do
            conn.send(:subscribe_to_internal_channel)
            conn.send(:process_internal_message, "type" => "disconnect")
          end
        end

        assert_equal 2, events.size, events.map(&:message)
        assert_semantic_logger_event(
          events[0], level: :info, message: "Registered connection", payload: {connection_identifier: "alice"}
        )
        assert_semantic_logger_event(
          events[1], level: :info, message: "Removing connection", payload: {connection_identifier: "alice"}
        )
      end

      it "logs an exception as one entry" do
        events = cable_events { connection.send(:process_internal_message, nil) }

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "Could not process internal message"
        )
        assert_kind_of NoMethodError, events.first.exception
      end
    end

    describe "a command" do
      def execute(conn, command)
        cable_events { inline_server { conn.subscriptions.execute_command(command.stringify_keys) } }
      end

      it "logs an unrecognized command without its data" do
        events = execute(
          connection, command: "dance", identifier: identifier, data: {password: "secret"}.to_json
        )

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "Received unrecognized command",
          payload: {command: "dance", identifier: {"channel" => "ChatChannel", "room" => "1"}}
        )
        refute_secret(events)
      end

      it "logs a channel that is not found" do
        events = execute(connection, command: "subscribe", identifier: {channel: "NoSuchChannel"}.to_json)

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :error,
          message: "Subscription class not found",
          payload: {channel_class: "NoSuchChannel"}
        )
      end

      it "does not subscribe to a class that is not a channel" do
        conn   = connection
        events = execute(conn, command: "subscribe", identifier: {channel: "Object"}.to_json)

        assert_equal "Subscription class not found", events.first.message
        assert_empty conn.subscriptions.identifiers
      end

      it "logs the confirmation of a subscription with its identifier filtered" do
        conn   = connection
        events = execute(conn, command: "subscribe", identifier: identifier(password: "secret"))

        assert_equal [identifier(password: "secret")], conn.subscriptions.identifiers
        assert_equal 1, events.size, events.map(&:message)
        assert_semantic_logger_event(
          events.first,
          level:            :debug,
          message:          "ChatChannel transmitted the subscription confirmation",
          payload_includes: {channel_class: "ChatChannel"}
        )
        if ActionCable.gem_version >= Gem::Version.new("8.0")
          assert_equal({"channel" => "ChatChannel", "room" => "1", "password" => "[FILTERED]"},
                       events.first.payload[:identifier])
        end

        assert_kind_of Float, events.first.duration
      end

      it "logs the rejection of a subscription" do
        events = execute(connection, command: "subscribe", identifier: identifier(room: "closed"))

        assert_equal 1, events.size, events.map(&:message)
        assert_semantic_logger_event(
          events.first,
          level:            :debug,
          message:          "ChatChannel transmitted the subscription rejection",
          payload_includes: {channel_class: "ChatChannel"}
        )
      end

      describe "with a subscription" do
        let(:conn) do
          connection.tap { |conn| execute(conn, command: "subscribe", identifier: identifier) }
        end

        def action_message(action, data = {})
          {command: "message", identifier: identifier, data: data.merge(action: action).to_json}
        end

        it "logs the action performed and what it transmitted, with their data filtered" do
          events = execute(conn, action_message(:speak, text: "hello", password: "secret"))

          assert_equal 2, events.size, events.map(&:message)
          assert_semantic_logger_event(
            events[0],
            level:   :debug,
            message: "ChatChannel transmitted",
            payload: {channel_class: "ChatChannel", data: {text: "hello", password: "[FILTERED]"}}
          )
          assert_semantic_logger_event(
            events[1],
            level:   :debug,
            message: "Performed ChatChannel#speak",
            payload: {
              channel_class: "ChatChannel",
              action:        :speak,
              data:          {"text" => "hello", "password" => "[FILTERED]"}
            }
          )
          assert_kind_of Float, events[1].duration
          refute_secret(events)
        end

        it "logs an action that raised as one error, with its exception" do
          events = execute(conn, action_message(:shout, password: "secret"))

          assert_equal 2, events.size, events.map(&:message)
          assert_semantic_logger_event(events[0], level: :debug, message: "Performed ChatChannel#shout")
          assert_semantic_logger_event(
            events[1],
            level:              :error,
            message:            "Could not execute command",
            payload:            {command: "message", identifier: {"channel" => "ChatChannel", "room" => "1"}},
            exception_includes: {message: "Too loud"}
          )
          refute_secret(events)
        end

        it "logs an action that it cannot process, with its data filtered" do
          events = execute(conn, action_message(:dance, password: "secret"))

          assert_equal 1, events.size, events.map(&:message)
          assert_semantic_logger_event(
            events.first,
            level:   :error,
            message: "Unable to process action",
            payload: {channel_class: "ChatChannel", action: :dance, data: {"password" => "[FILTERED]"}}
          )
        end

        it "logs unsubscribing, with the identifier filtered" do
          events = execute(conn, command: "unsubscribe", identifier: identifier)

          assert_equal 1, events.size, events.map(&:message)
          assert_semantic_logger_event(
            events.first,
            level:   :info,
            message: "Unsubscribing from channel",
            payload: {identifier: {"channel" => "ChatChannel", "room" => "1"}}
          )
        end

        it "logs unsubscribing from a subscription that it does not have, and the exception" do
          events = execute(conn, command: "unsubscribe", identifier: identifier(room: "2"))

          assert_equal ["Unsubscribing from channel", "Could not execute command"], events.map(&:message)
          assert_semantic_logger_event(events[1], level: :error)
          assert_kind_of RuntimeError, events[1].exception
        end
      end
    end

    describe "streams" do
      it "logs streaming from, and stopping streaming from, a broadcasting" do
        channel = ChatChannel.new(connection, identifier, room: "1")
        events  = cable_events do
          inline_server do
            channel.stream_from("chat_1")
            channel.stream_from("chat_2")
            channel.stop_stream_from("chat_1")
            channel.stop_all_streams
          end
        end

        assert_equal(
          ["ChatChannel is streaming", "ChatChannel is streaming", "ChatChannel stopped streaming",
           "ChatChannel stopped streaming"],
          events.select { |event| event.level == :info }.map(&:message)
        )
        assert_equal(
          %w[chat_1 chat_2 chat_1 chat_2],
          events.select { |event| event.level == :info }.map { |event| event.payload[:broadcasting] }
        )
      end
    end

    describe "a worker" do
      it "logs an exception as one entry" do
        receiver = Object.new
        def receiver.explode = raise("Boom")

        worker = ActionCable::Server::Worker.new(max_size: 1)
        events = cable_events { worker.invoke(receiver, :explode, connection: connection) }

        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:              :error,
          message:            "Error performing work",
          payload:            {receiver: "Object", method: :explode},
          exception_includes: {message: "Boom"}
        )
      ensure
        worker&.halt
      end
    end

    describe "a broadcast" do
      it "logs the broadcasting and the message, filtered, without truncating it" do
        text   = "x" * 400
        events = cable_events do
          inline_server { ActionCable.server.broadcast("chat_1", {text: text, password: "secret"}) }
        end

        assert_equal [["chat_1", {text: text, password: "secret"}.to_json]], pubsub.broadcasts
        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :debug,
          message: "Broadcast",
          payload: {broadcasting: "chat_1", message: {text: text, password: "[FILTERED]"}}
        )
        assert_kind_of Float, events.first.duration
      end
    end
  end
end

# Rails' own test helper for channels, whose connection logs to a logger of its own, while the
# events are logged through Action Cable's.
class ChatChannelTest < ActionCable::Channel::TestCase
  tests ChatChannel

  def test_logs_the_actions_of_a_channel_under_test
    events = semantic_logger_events do
      subscribe room: "1"
      perform :speak, text: "hello"
    end

    messages = events.select { |event| event.name == "ActionCable" }.map(&:message)

    assert_equal(
      ["ChatChannel transmitted the subscription confirmation", "ChatChannel transmitted",
       "Performed ChatChannel#speak"],
      messages
    )
    assert_equal [{"text" => "hello", "password" => nil}], transmissions
  end
end
