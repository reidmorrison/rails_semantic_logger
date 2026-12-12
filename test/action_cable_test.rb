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
        assert_kind_of Float, events[2].duration
      end

      it "times the connection without asking for its statistics, which an application may override" do
        klass   = Class.new(ApplicationCable::Connection) { def statistics = raise("statistics asked") }
        handler =
          if owns_socket?
            klass.new(ActionCable.server, rack_env)
          else
            # Minitest calls a callable stub, so the stub answers the callable that Rails calls.
            ActionCable.server.config.stub(:connection_class, proc { -> { klass } }) do
              ActionCable::Server::Socket.new(ActionCable.server, rack_env)
            end
          end
        events  = cable_events { handler.process }

        assert_equal "Finished", events.last.message
        assert_kind_of Float, events.last.duration
      end

      it "asks the connection when it started" do
        assert_kind_of Time, request_handler.send(:request_started_at)
      end

      it "logs the end without a duration for a connection that is not an ActionCable::Connection::Base" do
        skip "Up to Rails 8.1 the connection handles the request itself" if owns_socket?

        delegate = Class.new { def initialize(_server, _socket) = nil }
        # Minitest calls a callable stub, so the stub answers the callable that Rails calls.
        socket   = ActionCable.server.config.stub(:connection_class, proc { -> { delegate } }) do
          ActionCable::Server::Socket.new(ActionCable.server, rack_env)
        end
        events = cable_events { socket.process }

        assert_equal "Finished", events.last.message
        assert_nil events.last.duration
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

      it "logs a large identifier as text, cut short at 300 characters, with its length" do
        large  = identifier(padding: "x" * 1_000, password: "secret")
        events = execute(connection, command: "dance", identifier: large)

        payload = events.first.payload

        assert_nil payload[:identifier]
        assert_equal 300, payload[:identifier_text].length
        assert_includes payload[:identifier_text], "ChatChannel"
        assert_operator payload[:identifier_length], :>, 1_000
        refute_secret(events)
      end

      it "logs an identifier that is not the JSON of a Hash as filtered text, without its length" do
        events = execute(connection, command: "dance", identifier: "secret")

        assert_equal({command: "dance", identifier_text: "[FILTERED]"}, events.first.payload)
      end

      it "logs a large command as text, cut short at 300 characters, with its length" do
        command = "x" * 1_000_000
        events  = execute(connection, command: command, identifier: identifier)

        payload = events.first.payload

        assert_equal "Received unrecognized command", events.first.message
        assert_nil payload[:command]
        assert_equal command.truncate(300), payload[:command_text]
        assert_equal 1_000_000, payload[:command_length]
      end

      it "logs a command that is not a String as the text of its inspect, filtered" do
        command = {"name" => "dance", "password" => "secret"}
        events  = execute(connection, command: command, identifier: identifier)

        payload = events.first.payload
        text    = {"name" => "dance", "password" => "[FILTERED]"}.inspect

        assert_nil payload[:command]
        assert_equal text, payload[:command_text]
        assert_equal text.length, payload[:command_length]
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

      it "records no call site for an error entry, rather than a frame inside this gem" do
        call_site_level = SemanticLogger.call_site_level
        SemanticLogger.call_site_level = :error
        events = execute(connection, command: "subscribe", identifier: {channel: "NoSuchChannel"}.to_json)

        assert_equal "Subscription class not found", events.first.message
        assert_nil events.first.call_site
        assert_nil events.first.file_name_and_line
      ensure
        SemanticLogger.call_site_level = call_site_level
      end

      it "records no call site for the entry of a command that raised" do
        call_site_level = SemanticLogger.call_site_level
        SemanticLogger.call_site_level = :error
        events = execute(connection, command: "subscribe", identifier: {channel: "RUBY_VERSION"}.to_json)

        assert_equal "Could not execute command", events.first.message
        assert_nil events.first.file_name_and_line
      ensure
        SemanticLogger.call_site_level = call_site_level
      end

      # As Action Cable ignores it before it looks for the channel's class.
      it "ignores a subscription that the connection already has, whatever channel it names" do
        conn = connection
        id   = {channel: "NoSuchChannel"}.to_json
        conn.subscriptions.send(:subscriptions)[id] = Object.new
        events = execute(conn, command: "subscribe", identifier: id)

        assert_empty events
      end

      it "logs a long channel name that a client sent as text, cut short, with its length" do
        name   = "N" * 1000
        events = execute(connection, command: "subscribe", identifier: {channel: name}.to_json)

        assert_equal "Subscription class not found", events.first.message
        assert_equal({channel_class_text: "#{'N' * 297}...", channel_class_length: 1000}, events.first.payload)
      end

      it "does not call a constant that is not a module, that a client names as its channel" do
        conn   = connection
        events = execute(conn, command: "subscribe", identifier: {channel: "RUBY_VERSION"}.to_json)

        assert_equal ["Could not execute command"], events.map(&:message)
        assert_kind_of TypeError, events.first.exception
        assert_empty conn.subscriptions.identifiers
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
          level:   :debug,
          message: "ChatChannel transmitted the subscription confirmation",
          payload: {
            channel_class: "ChatChannel",
            identifier:    {"channel" => "ChatChannel", "room" => "1", "password" => "[FILTERED]"}
          }
        )
        assert_kind_of Float, events.first.duration
      end

      it "tags the confirmation with the connection's log tags, outside a worker" do
        conn = ActionCable.server.config.stub(:log_tags, ["Cable"]) { connection }
        conn.logger.add_tags("user-42")
        events = execute(conn, command: "subscribe", identifier: identifier)

        assert_equal "ChatChannel transmitted the subscription confirmation", events.first.message
        assert_equal %w[Cable user-42], events.first.tags
      end

      it "does not repeat the connection's log tags that the thread already has" do
        conn = connection
        conn.logger.add_tags("user-42")
        events = SemanticLogger.tagged("user-42") { execute(conn, command: "subscribe", identifier: identifier) }

        assert_equal %w[user-42], events.first.tags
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
              data:          {"text" => "hello", "password" => "[FILTERED]"},
              gc_time:       events[1].payload[:gc_time]
            }
          )
          assert_kind_of Float, events[1].duration
          assert_kind_of Float, events[1].payload[:gc_time]
          refute_secret(events)
        end

        it "tags the action and what it transmitted with the connection's log tags" do
          conn.logger.add_tags("user-42")
          events = execute(conn, action_message(:speak, text: "hello"))

          assert_equal [%w[user-42], %w[user-42]], events.map(&:tags)
        end

        it "logs an action that raised as failed, and its exception once, as one error" do
          events = execute(conn, action_message(:shout, password: "secret"))

          assert_equal 2, events.size, events.map(&:message)
          assert_semantic_logger_event(
            events[0],
            level:   :debug,
            message: "Failed to perform ChatChannel#shout",
            payload: {
              channel_class:   "ChatChannel",
              action:          :shout,
              data:            {"password" => "[FILTERED]"},
              exception_class: "ArgumentError",
              gc_time:         events[0].payload[:gc_time]
            }
          )
          assert_kind_of Float, events[0].payload[:gc_time]
          assert_nil events[0].exception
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

        it "logs a long action that a client asked for as text, cut short, with its length" do
          events = execute(conn, action_message("d" * 1000))

          assert_equal "Unable to process action", events.first.message
          assert_equal "#{'d' * 297}...", events.first.payload[:action_text]
          assert_equal 1000, events.first.payload[:action_length]
          refute events.first.payload.key?(:action)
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
      def broadcast(message)
        cable_events { inline_server { ActionCable.server.broadcast("chat_1", message) } }
      end

      it "logs the broadcasting and a small message as a Hash, filtered" do
        events = broadcast({text: "hello", password: "secret"})

        assert_equal [["chat_1", {text: "hello", password: "secret"}.to_json]], pubsub.broadcasts
        assert_equal 1, events.size
        assert_semantic_logger_event(
          events.first,
          level:   :debug,
          message: "Broadcast",
          payload: {broadcasting: "chat_1", message: {text: "hello", password: "[FILTERED]"}}
        )
        assert_nil events.first.payload[:message_text]
        assert_nil events.first.payload[:message_length]
        assert_kind_of Float, events.first.duration
        refute_secret(events)
      end

      it "logs a String as text, cut short at 300 characters, with its length" do
        events = broadcast("<turbo-stream>#{'x' * 400}</turbo-stream>")

        message = events.first.payload[:message_text]

        assert_nil events.first.payload[:message]
        assert_equal 300, message.length
        assert message.start_with?("<turbo-stream>xxx")
        assert_equal 429, events.first.payload[:message_length]
      end

      it "logs a short String as text too, with its length" do
        events = broadcast("hello")

        assert_nil events.first.payload[:message]
        assert_equal "hello", events.first.payload[:message_text]
        assert_equal 5, events.first.payload[:message_length]
      end

      it "logs a small Array as the text of its inspect, with each of its values filtered" do
        events = broadcast([{password: "secret", text: "hi"}, "yes"])

        text = [{password: "[FILTERED]", text: "hi"}, "yes"].inspect

        assert_nil events.first.payload[:message]
        assert_equal text, events.first.payload[:message_text]
        assert_equal text.length, events.first.payload[:message_length]
        refute_secret(events)
      end

      it "logs a value alone as the text of its inspect, so that message only ever holds a Hash" do
        [5, :ok, true].each do |value|
          events = broadcast(value)

          assert_nil events.first.payload[:message]
          assert_equal value.inspect, events.first.payload[:message_text]
          assert_equal value.inspect.length, events.first.payload[:message_length]
        end
      end

      it "logs a large Array as the first 300 characters of its inspect, with its whole length" do
        message = {items: Array.new(10_000) { |i| {id: i} }}
        events  = broadcast(message)

        logged = events.first.payload[:message_text]

        assert_nil events.first.payload[:message]
        assert_equal 300, logged.length
        assert_equal message.inspect.truncate(300), logged
        assert_equal message.inspect.length, events.first.payload[:message_length]
      end

      it "logs a message holding a String longer than 300 characters as text, cut short" do
        message = {text: "x" * 400}
        events  = broadcast(message)

        assert_nil events.first.payload[:message]
        assert_equal message.inspect.truncate(300), events.first.payload[:message_text]
        assert_equal message.inspect.length, events.first.payload[:message_length]
      end

      it "logs a message holding an object other than plain data as the text of its inspect, filtered" do
        model   = Struct.new(:id, :name).new(1, "Jack")
        events  = broadcast({user: model, password: "secret"})

        logged = events.first.payload[:message_text]

        assert_nil events.first.payload[:message]
        assert_kind_of String, logged
        assert_includes logged, "Jack"
        assert_includes logged, "[FILTERED]"
        assert_equal logged.length, events.first.payload[:message_length]
        refute_secret(events)
      end

      it "filters a secret inside a large message before it is cut short" do
        message = [{password: "secret"}, {items: Array.new(1_000) { |i| {password: "secret", id: i} }}]
        events  = broadcast(message)

        logged = events.first.payload[:message_text]

        assert_nil events.first.payload[:message]
        assert_kind_of String, logged
        assert_includes logged, "[FILTERED]"
        assert_operator events.first.payload[:message_length], :>, 300
        refute_secret(events)
      end
    end

    describe "a name that a client sent" do
      def name_payload(name) = RailsSemanticLogger::ActionCable::LoggedData.name_payload(:action, name)

      it "is logged as it is while it is short" do
        assert_equal({action: :speak}, name_payload(:speak))
        assert_equal({action: "speak"}, name_payload("speak"))
      end

      it "is logged as text cut short, with its length, when long" do
        assert_equal({action_text: "#{'s' * 297}...", action_length: 301}, name_payload(:"#{'s' * 301}"))
      end

      # Which no filter could make safe.
      it "is logged as [FILTERED], without a length, when it is not a String or Symbol" do
        assert_equal({action_text: "[FILTERED]"}, name_payload({"password" => "secret"}))
      end

      it "is not logged when there is none" do
        assert_empty name_payload(nil)
      end
    end

    describe "the filter of a configuration" do
      let(:config) { Struct.new(:filter_parameters).new([:password]) }

      before { RailsSemanticLogger::ActionCable::LoggedData.reset_filter }
      after { RailsSemanticLogger::ActionCable::LoggedData.reset_filter }

      it "is built once for each set of filter parameters" do
        filter = RailsSemanticLogger::ActionCable::LoggedData.filter(config)

        assert_same filter, RailsSemanticLogger::ActionCable::LoggedData.filter(config)
      end

      it "is built again when the filter parameters change" do
        filter = RailsSemanticLogger::ActionCable::LoggedData.filter(config)
        config.filter_parameters << :token
        changed = RailsSemanticLogger::ActionCable::LoggedData.filter(config)

        refute_same filter, changed
        assert_equal({"token" => "[FILTERED]"}, changed.filter("token" => "abc"))
      end

      it "is built again when a String filter parameter is changed in place" do
        config.filter_parameters = [+"password"]
        filter = RailsSemanticLogger::ActionCable::LoggedData.filter(config)
        config.filter_parameters.first.replace("token")
        changed = RailsSemanticLogger::ActionCable::LoggedData.filter(config)

        refute_same filter, changed
        assert_equal({"token" => "[FILTERED]"}, changed.filter("token" => "abc"))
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

  # From Rails 8.2 the connection under test logs through a tagged logger proxy, as a real one does.
  def test_tags_the_entries_of_a_channel_under_test_with_the_connection_s_log_tags
    stub_connection
    skip "Rails' connection under test has no log tags before Rails 8.2" unless connection.logger.respond_to?(:add_tags)

    connection.logger.add_tags("user-42")
    events = semantic_logger_events do
      subscribe room: "1"
      perform :speak, text: "hello"
    end

    cable_events = events.select { |event| event.name == "ActionCable" }

    assert_equal 3, cable_events.size
    assert_equal [%w[user-42]] * 3, cable_events.map(&:tags)
  end
end
