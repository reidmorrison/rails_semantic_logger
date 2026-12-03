module RailsSemanticLogger
  module Metrics
    # Records how long each operation of an Active Storage service takes, as
    # `rails.active_storage.operation.duration`, since no OpenTelemetry convention covers object
    # storage. By the operation and the kind of service, never by the key, the prefix or the URL,
    # each of which differs for every file.
    #
    # Previewing, analyzing and transforming a file are not recorded: they are processing, which runs
    # a tool such as ImageMagick or ffmpeg, rather than an operation of the service, and a preview
    # includes the download of its file, which is recorded already.
    class ActiveStorage < Subscriber
      # The logger of Active Storage, whose name is the meter of its metrics.
      def self.logger
        ::ActiveStorage.logger
      end

      # The dimensions it records, which no sensitive key redacts (see Metrics.declare_dimension_keys).
      DIMENSION_KEYS = %w[rails.active_storage.operation.name rails.active_storage.service error.type].freeze

      NAME = "rails.active_storage.operation.duration".freeze

      # The operations that Active Storage's services instrument, each "service_<operation>.active_storage".
      # Not every service has each: only GCS updates the metadata, and only a mirror mirrors.
      OPERATIONS = %w[
        upload download streaming_download download_chunk delete delete_prefixed exist url
        update_metadata mirror
      ].freeze

      OPERATIONS.each do |operation|
        define_method(:"service_#{operation}") { |event| record(operation, event) }
      end

      private

      # By operation and the kind of service that Active Storage names in the event, such as "Disk",
      # "S3" or "Mirror" (its class's name without "Service", so a custom service adds its own), and
      # the class of the exception that an operation raised. Active Storage instruments a streamed
      # download together with the block that the caller gives each chunk to, so its duration and
      # error.type include the caller's work, such as writing each chunk to a client that disconnects.
      def record(operation, event)
        payload    = event.payload
        dimensions = {"rails.active_storage.operation.name" => operation}
        dimensions["rails.active_storage.service"] = payload[:service].to_s if payload[:service]
        error = raised_error_type(payload)
        dimensions["error.type"] = error if error
        time(NAME, event, dimensions)
      end
    end
  end
end
