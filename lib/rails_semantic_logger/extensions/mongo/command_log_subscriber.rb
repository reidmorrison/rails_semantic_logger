# Logs the commands of the MongoDB Ruby driver as structured entries, through
# RailsSemanticLogger::Mongo::CommandLog, in place of the text that the driver's
# Mongo::Monitoring::CommandLogSubscriber logs. RailsSemanticLogger::Mongo::CommandLog.attach prepends
# it, only when the driver supports it.
#
# The driver subscribes a CommandLogSubscriber of its own to the commands of every client it creates
# (Mongo::Monitoring#initialize), with the client's options, and offers no switch for it alone:
# `monitoring: false` turns off every subscriber of the client. So its three methods are replaced,
# for each client, rather than a subscriber added for every client.
#
# Only for a client that logs through the driver's logger, Mongo::Logger.logger, which the engine
# replaced, and which the driver's subscriber reads on each command, so a client created before the
# engine replaced it is logged too. A client given a logger of its own, with `logger:`, chose where
# its commands are logged: it keeps the driver's text in that logger, and no structured entry is
# logged for it. Semantic Logger's MongoDB appender is one: an entry for each of its inserts would be
# written by another insert, forever.
#
# Whether to truncate the command is the client's `truncate_logs` option, which the driver's
# subscriber holds and answers with its own `truncating?`.
module RailsSemanticLogger
  module Extensions
    module Mongo
      module CommandLogSubscriber
        # Nothing is logged until the command completes, when its started event is known too.
        def started(event)
          super unless rails_semantic_logger_structured?
        end

        def succeeded(event)
          return super unless rails_semantic_logger_structured?

          RailsSemanticLogger::Mongo::CommandLog.instance.succeeded(logger, event, truncate: truncating?)
        end

        def failed(event)
          return super unless rails_semantic_logger_structured?

          RailsSemanticLogger::Mongo::CommandLog.instance.failed(logger, event, truncate: truncating?)
        end

        private

        def rails_semantic_logger_structured?
          logger.equal?(::Mongo::Logger.logger)
        end
      end
    end
  end
end
