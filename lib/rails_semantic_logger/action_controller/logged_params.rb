module RailsSemanticLogger
  module ActionController
    # Knows how the parameters of a request are logged in its Completed entry: as a Hash, without the
    # parameters that Rails adds from the route, such as the controller and action, which the entry
    # names already, and with each uploaded file, at any depth, such as the `image` of
    # `article[image]`, as its `inspect`, since logging to JSON would log its whole tempfile.
    #
    # Parameters that are not a Hash are logged as they are (see
    # https://github.com/reidmorrison/rails_semantic_logger/pull/37).
    module LoggedParams
      INTERNAL_PARAMS = %w[controller action format _method only_path].freeze

      # Returns the parameters to log, or nil when there are none to log.
      def self.call(params)
        params = params.to_unsafe_h if params.is_a?(::ActionController::Parameters)
        return params unless params.is_a?(Hash)

        loggable(params.except(*INTERNAL_PARAMS)).presence
      end

      def self.loggable(value)
        case value
        when Hash
          value.transform_values { |nested| loggable(nested) }
        when Array
          value.map { |nested| loggable(nested) }
        else
          uploaded_file?(value) ? value.inspect : value
        end
      end

      def self.uploaded_file?(value)
        value.is_a?(::ActionDispatch::Http::UploadedFile) ||
          (defined?(::Rack::Multipart::UploadedFile) && value.is_a?(::Rack::Multipart::UploadedFile))
      end

      private_class_method :loggable, :uploaded_file?
    end
  end
end
