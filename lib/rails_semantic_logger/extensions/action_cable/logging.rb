# Action Cable logs text directly through its logger, with the values in the message, rather than
# through a log subscriber that this gem could swap. These patches log the same facts, at the same
# levels, as structured entries: a fixed message, the values in the payload, and an exception as the
# entry's exception. Where Action Cable also instruments an event, RailsSemanticLogger::ActionCable::
# LogSubscriber logs it instead, and the patch only removes the line that Action Cable logs.
#
# Each patch replaces one method and is prepended to the class that defines it. A patch that wraps the
# method, or answers the message that the method logs, is preferred to one that copies it. A copied
# method must be compared with its upstream source for each supported Rails version when Rails
# changes:
#
#   Rails 8.1: https://github.com/rails/rails/tree/8-1-stable/actioncable/lib/action_cable
#   Rails 8.0: https://github.com/rails/rails/tree/8-0-stable/actioncable/lib/action_cable
#   Rails 7.2: https://github.com/rails/rails/tree/7-2-stable/actioncable/lib/action_cable
#   Rails 8.2: https://github.com/rails/rails/tree/main/actioncable/lib/action_cable
#
# Rails 8.2 moved the WebSocket out of ActionCable::Connection::Base into ActionCable::Server::Socket,
# and changed the methods that Connection, Subscriptions and Streams below copy, so those are applied
# only to the earlier layout, and Rails 8.2 still logs their lines as text.
#
# Each entry gives its own call site, rather than leave Semantic Logger to find one: Semantic Logger
# skips this gem's frames, so it would record the Action Cable frame that called the code that logs,
# such as where the connection dispatches a command, never the application's code. An entry about what
# the application's code did, such as starting or stopping a stream, records that code, as it is on the
# stack (.application_call_site); an entry about an exception records where the application raised it
# (.exception_call_site); and an entry about what a client sent, or about what Action Cable does on its
# own, such as a request that it handles or a connection that it registers, records none
# (`call_site: false`).
#
# Applied from Action Cable's own load hooks, so that nothing here loads Action Cable.
module RailsSemanticLogger
  module ActionCable
    module Logging
      # Whether ActionCable::Connection::Base owns the WebSocket, as it does up to Rails 8.1.
      def self.connection_owns_socket?
        !defined?(::ActionCable::Server::Socket)
      end

      # Returns the call site of an entry logged at the level about what the application's code did, or
      # nil when the entry records none (see RailsSemanticLogger.call_site?): the application code on the
      # stack (see RailsSemanticLogger::ApplicationFrame.on_stack), else false, so that the entry records
      # no call site rather than Action Cable's frame, as when Action Cable stops the streams of a
      # subscription that a client ended.
      #
      # The level is asked of Action Cable's logger, which each connection's proxy forwards to, as the
      # proxy answers no level.
      def self.application_call_site(level)
        return unless RailsSemanticLogger.call_site?(::ActionCable::Server::Base.logger, level)

        RailsSemanticLogger::ApplicationFrame.on_stack(::Rails.backtrace_cleaner).call_site || false
      end

      # Returns the call site of an error entry about the exception, or nil when the entry records none:
      # where the application raised the exception, else false (see
      # RailsSemanticLogger.exception_call_site), with the level asked of Action Cable's logger, as above.
      def self.exception_call_site(exception)
        logger = ::ActionCable::Server::Base.logger
        RailsSemanticLogger.exception_call_site(exception, ::Rails.backtrace_cleaner, logger, :error)
      end

      # The connection's request: ActionCable::Connection::Base up to Rails 8.1, and
      # ActionCable::Server::Socket from Rails 8.2. Answers the messages that Action Cable logs about it
      # with entries rather than text, so that the methods that log them are left as they are. Action
      # Cable handles the request, with none of the application's code behind it, so no entry records a
      # call site.
      module Request
        def on_error(message)
          logger.error(message: "WebSocket error occurred", payload: {error: message}, call_site: false)
        end

        private

        def started_request_message
          {
            message:   "Started",
            payload:   {
              method:    request.request_method,
              path:      request.filtered_path,
              websocket: !websocket.possible?.nil?,
              ip:        request.ip
            },
            call_site: false
          }
        end

        # With how long the connection was open, from when the connection was created (see Connection
        # and Socket below), when it is known.
        def finished_request_message
          entry = {
            message:   "Finished",
            payload:   {
              method:    request.request_method,
              path:      request.filtered_path,
              websocket: !websocket.possible?.nil?,
              ip:        request.ip
            },
            call_site: false
          }
          started_at       = request_started_at
          entry[:duration] = (Time.now - started_at) * 1000 if started_at
          entry
        end

        def successful_request_message
          {message: "Successfully upgraded to WebSocket", payload: upgrade_headers, call_site: false}
        end

        def invalid_request_message
          {message: "Failed to upgrade to WebSocket", payload: upgrade_headers, call_site: false}
        end

        # The headers that the upgrade to a WebSocket depends on, leaving out those that the request
        # does not have.
        def upgrade_headers
          {
            method:          env["REQUEST_METHOD"],
            http_connection: env["HTTP_CONNECTION"],
            http_upgrade:    env["HTTP_UPGRADE"]
          }.compact
        end
      end

      # ActionCable::Connection::Base, on every Rails version. Answers when the connection was created,
      # which it keeps for its #statistics. That public method is a hook that applications override (to
      # report their own health checks), so the connection answers its start time apart from it.
      module StartedAt
        # Returns [Time] when the connection was created, or nil when it does not know.
        def rails_semantic_logger_started_at
          @started_at
        end
      end

      # ActionCable::Server::Socket from Rails 8.2, which creates its connection as it is created.
      module Socket
        private

        # When its connection was created, as the connection answers it, or nil when the connection
        # does not know: Rails calls the connection a delegate, which need not be an
        # ActionCable::Connection::Base.
        def request_started_at
          connection.rails_semantic_logger_started_at if connection.respond_to?(:rails_semantic_logger_started_at)
        end
      end

      # ActionCable::Connection::MessageBuffer up to Rails 8.1, and ActionCable::Server::Socket::
      # MessageBuffer from Rails 8.2, the same class moved, which buffers what the WebSocket receives
      # until the connection is ready for it.
      module MessageBuffer
        # Wraps Action Cable's, so that whether a message is valid stays Action Cable's own decision, and
        # logs one that is not, such as a binary frame, which any client can send, with its class in the
        # payload rather than in the message.
        def append(message)
          return super if valid?(message)

          connection.logger.error(
            message:   "Couldn't handle non-string message",
            payload:   {message_class: message.class.name},
            call_site: false
          )
        end
      end

      # ActionCable::Connection::Base up to Rails 8.1.
      module Connection
        # Logs nothing, for #allow_request_origin?.
        QUIET_LOGGER = ::Logger.new(nil)

        # Copied. A message that arrives after the WebSocket closed is not logged, as it may hold a
        # secret: only its command and the subscription that it names, filtered.
        def dispatch_websocket_message(websocket_message)
          if websocket.alive?
            handle_channel_command decode(websocket_message)
          else
            logger.error(
              message:   "Ignoring message processed after the WebSocket was closed",
              payload:   ignored_message(websocket_message),
              call_site: false
            )
          end
        end

        private

        # Wraps Action Cable's check, so that whether a request's origin is allowed stays Action
        # Cable's own decision, and logs the origin that it refused. Action Cable logs a refusal, and
        # only a refusal, as it returns false, so its logger is replaced while it checks: the
        # connection has only just been created, by the request that is checking, so nothing else logs
        # through it meanwhile.
        def allow_request_origin?
          allowed = without_logging { super }
          unless allowed
            logger.error(message: "Request origin not allowed", payload: {origin: env["HTTP_ORIGIN"]}, call_site: false)
          end
          allowed
        end

        def without_logging
          connection_logger = @logger
          @logger           = QUIET_LOGGER
          yield
        ensure
          @logger = connection_logger
        end

        # Copied. Action Cable registers the connection once the application's #connect has returned.
        def subscribe_to_internal_channel
          return unless connection_identifier.present?

          callback = ->(message) { process_internal_message decode(message) }
          @_internal_subscriptions ||= []
          @_internal_subscriptions << [internal_channel, callback]

          server.event_loop.post { pubsub.subscribe(internal_channel, callback) }
          logger.info(
            message:   "Registered connection",
            payload:   {connection_identifier: connection_identifier},
            call_site: false
          )
        end

        # When the connection was created (see StartedAt).
        def request_started_at
          rails_semantic_logger_started_at
        end

        def ignored_message(websocket_message)
          LoggedData.command(decode(websocket_message), LoggedData.filter(config))
        rescue StandardError
          {}
        end
      end

      # ActionCable::Connection::InternalChannel, through ActionCable::Connection::Base.
      module InternalChannel
        private

        # Copied. An exception is logged as one entry, rather than its message and its backtrace as two.
        # A connection is removed when the pubsub delivers a disconnect message, broadcast through
        # ActionCable::RemoteConnections, with none of the application's code on the stack.
        def process_internal_message(message)
          case message["type"]
          when "disconnect"
            logger.info(
              message:   "Removing connection",
              payload:   {connection_identifier: connection_identifier},
              call_site: false
            )
            close(reason:    ::ActionCable::INTERNAL[:disconnect_reasons][:remote],
                  reconnect: message.fetch("reconnect", true))
          end
        rescue Exception => e # rubocop:disable Lint/RescueException -- as Action Cable does
          logger.error(
            message:   "Could not process internal message",
            payload:   {connection_identifier: connection_identifier},
            exception: e,
            call_site: Logging.exception_call_site(e)
          )
          close
        end
      end

      # ActionCable::Connection::Subscriptions up to Rails 8.1. A command's data is never logged, as it
      # may hold a secret: only the command and the subscription that it names, filtered.
      module Subscriptions
        # Copied. An exception is logged as the entry's exception, with its whole backtrace.
        def execute_command(data)
          case data["command"]
          when "subscribe"   then add data
          when "unsubscribe" then remove data
          when "message"     then perform_action data
          else
            logger.error(message: "Received unrecognized command", payload: logged_command(data), call_site: false)
          end
        rescue Exception => e # rubocop:disable Lint/RescueException -- as Action Cable does
          @connection.rescue_with_handler(e)
          logger.error(
            message:   "Could not execute command",
            payload:   logged_command(data),
            exception: e,
            call_site: Logging.exception_call_site(e)
          )
        end

        # Wraps Action Cable's, so that which channel a client may subscribe to stays Action Cable's own
        # decision, and logs a channel that is not found rather than having Action Cable log it. A
        # subscription that the connection already has is ignored first, as Action Cable ignores it,
        # whatever channel it names.
        def add(data)
          id_key = data["identifier"]
          channel_name = ActiveSupport::JSON.decode(id_key).with_indifferent_access[:channel]
          return if subscriptions.key?(id_key)

          channel = channel_name.safe_constantize
          # As Action Cable checks it: Module#> raises a TypeError for a constant that is not a module,
          # without calling it, rather than calling `<` on whatever object a client names.
          return super if channel && ::ActionCable::Channel::Base > channel # rubocop:disable Style/YodaCondition

          logger.error(
            message:   "Subscription class not found",
            payload:   LoggedData.name_payload(:channel_class, channel_name),
            call_site: false
          )
        end

        # Copied.
        def remove(data)
          filter = LoggedData.filter(connection.config)
          logger.info(
            message:   "Unsubscribing from channel",
            payload:   LoggedData.subscription_identifier_payload(data["identifier"], filter),
            call_site: false
          )
          remove_subscription find(data)
        end

        private

        def logged_command(data)
          LoggedData.command(data, LoggedData.filter(connection.config))
        end
      end

      # ActionCable::Channel::Base. The events that it instruments are logged by the log subscriber, so
      # the lines that Action Cable logs about them are removed.
      #
      # Action Cable logged those lines through the channel's logger, the connection's proxy, which adds
      # the connection's log tags (`config.action_cable.log_tags`, and those that its `connect` added).
      # The log subscriber logs through the logger that the proxy wraps, so each event is instrumented
      # within the connection's tags (#with_connection_tags), wherever it happens: in a worker, or in
      # the event loop that confirms a subscription once its streams are subscribed.
      module Channel
        # Wraps Action Cable's, which performs an action that the channel can process, and logs one that
        # it cannot, with its arguments filtered, as Action Cable logs them.
        def perform_action(data)
          action = extract_action(data)
          return with_connection_tags { super } if processable_action?(action)

          arguments = data.except("action")
          logger.error(
            message:   "Unable to process action",
            payload:   {
              channel_class: self.class.name,
              **LoggedData.name_payload(:action, action),
              **(arguments.empty? ? {} : LoggedData.payload(:data, arguments, parameter_filter))
            }.compact,
            call_site: false
          )
        end

        # Copied. Called by the application's code, or by Action Cable as a subscription ends.
        def stop_all_streams
          call_site = Logging.application_call_site(:info)
          streams.each do |broadcasting, callback|
            pubsub.unsubscribe broadcasting, callback
            log_stopped_streaming(broadcasting, call_site)
          end.clear
        end

        private

        # Copied, without the line that it logs: the perform_action event is logged instead.
        def dispatch_action(action, data)
          if method(action).arity == 1
            public_send action, data
          else
            public_send action
          end
        rescue Exception => e # rubocop:disable Lint/RescueException -- as Action Cable does
          rescue_with_handler(e) || raise
        end

        # Copied, without the line that it logs: the transmit event is logged instead.
        def transmit(data, via: nil)
          payload = {channel_class: self.class.name, data: data, via: via}
          with_connection_tags do
            ActiveSupport::Notifications.instrument("transmit.action_cable", payload) do
              connection.transmit identifier: @identifier, message: data
            end
          end
        end

        # Copied, without the line that it logs: the event is logged instead.
        def transmit_subscription_confirmation
          return if subscription_confirmation_sent?

          with_connection_tags do
            ActiveSupport::Notifications.instrument(
              "transmit_subscription_confirmation.action_cable", channel_class: self.class.name, identifier: @identifier
            ) do
              connection.transmit identifier: @identifier, type: ::ActionCable::INTERNAL[:message_types][:confirmation]
              @subscription_confirmation_sent = true
            end
          end
        end

        # Copied, without the line that it logs: the event is logged instead.
        def transmit_subscription_rejection
          with_connection_tags do
            ActiveSupport::Notifications.instrument(
              "transmit_subscription_rejection.action_cable", channel_class: self.class.name, identifier: @identifier
            ) do
              connection.transmit identifier: @identifier, type: ::ActionCable::INTERNAL[:message_types][:rejection]
            end
          end
        end

        # Applies the connection's log tags to everything logged while the block runs, through the
        # proxy that owns them, as Semantic Logger's tags belong to the thread rather than to a logger.
        # The proxy leaves out the tags that the thread already has, such as in a worker, which applies
        # them while it works. The proxy is given the logger that the log subscriber logs through. The
        # connection of Rails' ActionCable::Channel::TestCase, up to Rails 8.1, logs to a logger of its
        # own, which is not a proxy and has no tags to apply.
        def with_connection_tags(&)
          return yield unless logger.respond_to?(:tag)

          logger.tag(::ActionCable::Server::Base.logger, &)
        end

        # The call site is that of the application code that stopped streaming (see
        # Logging.application_call_site).
        def log_stopped_streaming(broadcasting, call_site)
          logger.info(
            message:   "#{self.class.name} stopped streaming",
            payload:   {channel_class: self.class.name, broadcasting: broadcasting},
            call_site: call_site
          )
        end
      end

      # ActionCable::Channel::Streams, through ActionCable::Channel::Base, up to Rails 8.1.
      module Streams
        # Copied. The entry is logged once the pubsub has subscribed to the broadcasting, in another
        # thread, so the application code that streams from it is found as it calls this method.
        def stream_from(broadcasting, callback = nil, coder: nil, &block)
          return if unsubscribed?

          broadcasting = String(broadcasting)

          # Don't send the confirmation until pubsub#subscribe is successful
          defer_subscription_confirmation!

          # Build a stream handler by wrapping the user-provided callback with a decoder
          # or defaulting to a JSON-decoding retransmitter.
          handler                = worker_pool_stream_handler(broadcasting, callback || block, coder: coder)
          streams[broadcasting]  = handler
          call_site              = Logging.application_call_site(:info)

          connection.server.event_loop.post do
            pubsub.subscribe(broadcasting, handler, lambda do
              ensure_confirmation_sent
              logger.info(
                message:   "#{self.class.name} is streaming",
                payload:   {channel_class: self.class.name, broadcasting: broadcasting},
                call_site: call_site
              )
            end)
          end
        end

        # Copied.
        def stop_stream_from(broadcasting)
          callback = streams.delete(broadcasting)
          return unless callback

          pubsub.unsubscribe(broadcasting, callback)
          log_stopped_streaming(broadcasting, Logging.application_call_site(:info))
        end
      end

      # ActionCable::Server::Worker.
      module Worker
        # Copied. An exception is logged as one entry, rather than its message and its backtrace as two.
        def invoke(receiver, method, *args, connection:, &block)
          work(connection) do
            receiver.send method, *args, &block
          rescue Exception => e # rubocop:disable Lint/RescueException -- as Action Cable does
            logger.error(
              message:   "Error performing work",
              payload:   {receiver: receiver.class.name, method: method},
              exception: e,
              call_site: Logging.exception_call_site(e)
            )

            receiver.handle_exception if receiver.respond_to?(:handle_exception)
          end
        end
      end

      # ActionCable::Server::Broadcasting::Broadcaster.
      module Broadcaster
        # Copied, without the line that it logs: the broadcast event is logged instead.
        def broadcast(message)
          payload = {broadcasting: broadcasting, message: message, coder: coder}
          ActiveSupport::Notifications.instrument("broadcast.action_cable", payload) do
            encoded = coder ? coder.encode(message) : message
            server.pubsub.broadcast broadcasting, encoded
          end
        end
      end
    end
  end
end

ActiveSupport.on_load(:action_cable, run_once: true) do
  logging = RailsSemanticLogger::ActionCable::Logging
  ActionCable::Server::Broadcasting::Broadcaster.prepend(logging::Broadcaster)
  ActionCable::Server::Worker.prepend(logging::Worker)

  unless logging.connection_owns_socket?
    ActionCable::Server::Socket.prepend(logging::Request, logging::Socket)
    ActionCable::Server::Socket::MessageBuffer.prepend(logging::MessageBuffer)
  end
end

ActiveSupport.on_load(:action_cable_connection, run_once: true) do
  logging = RailsSemanticLogger::ActionCable::Logging
  prepend(logging::StartedAt, logging::InternalChannel)

  if logging.connection_owns_socket?
    prepend(logging::Request, logging::Connection)
    ActionCable::Connection::Subscriptions.prepend(logging::Subscriptions)
    ActionCable::Connection::MessageBuffer.prepend(logging::MessageBuffer)
  end
end

ActiveSupport.on_load(:action_cable_channel, run_once: true) do
  logging = RailsSemanticLogger::ActionCable::Logging
  prepend(logging::Channel)
  prepend(logging::Streams) if logging.connection_owns_socket?
end
