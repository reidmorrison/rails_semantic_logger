require "mongo"

# Stops the text that the MongoDB Ruby driver logs for each command, which
# RailsSemanticLogger::Mongo::CommandSubscriber logs as structured entries instead.
#
# The driver subscribes a new Mongo::Monitoring::CommandLogSubscriber to the commands of every client
# it creates (Mongo::Monitoring#initialize), and it offers no switch for that subscriber alone:
# `monitoring: false` turns off every subscriber of the client, the application's own and the
# structured one included, and the subscriber logs whenever its logger is at :debug, the level of the
# structured entries too. So its three methods are replaced, rather than each client's monitoring.
#
# Only for a client that logs through the driver's logger, Mongo::Logger.logger, which the engine
# replaced. A client given a logger of its own, with `logger:`, keeps the driver's text in it.
module RailsSemanticLogger
  module Extensions
    module Mongo
      module CommandLogSubscriber
        def started(event)
          super unless logger.equal?(::Mongo::Logger.logger)
        end

        def succeeded(event)
          super unless logger.equal?(::Mongo::Logger.logger)
        end

        def failed(event)
          super unless logger.equal?(::Mongo::Logger.logger)
        end
      end
    end
  end
end

Mongo::Monitoring::CommandLogSubscriber.prepend(RailsSemanticLogger::Extensions::Mongo::CommandLogSubscriber)
