# ActiveModelSerializers tags its rendering through logger.formatter.current_tags, which a Semantic
# Logger logger has no formatter for. Tag through Semantic Logger instead, without AMS's positional
# active_model_serializers tag, and give SerializableResource a logger of its own name.
require "active_model_serializers/logging"

module ActiveModelSerializers
  module Logging
    include SemanticLogger::Loggable

    private

    undef_method :tag_logger
    def tag_logger(*tags, &)
      logger.tagged(*tags, &)
    end
  end

  class SerializableResource
    include SemanticLogger::Loggable
  end
end
