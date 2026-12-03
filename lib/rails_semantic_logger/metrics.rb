module RailsSemanticLogger
  # The metrics that Rails Semantic Logger records for Rails, named after the OpenTelemetry semantic
  # conventions where one exists. They are recorded whatever is logged, and cost almost nothing until
  # the application adds a metric appender, such as `metric: :otlp`.
  #
  # Each recorder records its metrics through its component's logger, such as Rack's or Sidekiq's, as
  # Semantic Logger takes the name of the logger that records a metric as the metric's meter: one
  # meter for each component, never one for each controller or job class, which are dimensions.
  module Metrics
    autoload :ActionCable, "rails_semantic_logger/metrics/action_cable"
    autoload :ActionCableServer, "rails_semantic_logger/metrics/action_cable_server"
    autoload :ActionController, "rails_semantic_logger/metrics/action_controller"
    autoload :ActionMailer, "rails_semantic_logger/metrics/action_mailer"
    autoload :ActionView, "rails_semantic_logger/metrics/action_view"
    autoload :ActiveJob, "rails_semantic_logger/metrics/active_job"
    autoload :ActiveRecord, "rails_semantic_logger/metrics/active_record"
    autoload :ActiveStorage, "rails_semantic_logger/metrics/active_storage"
    autoload :Cache, "rails_semantic_logger/metrics/cache"
    autoload :Mongo, "rails_semantic_logger/metrics/mongo"
    autoload :ConnectionPools, "rails_semantic_logger/metrics/connection_pools"
    autoload :Puma, "rails_semantic_logger/metrics/puma"
    autoload :SidekiqQueues, "rails_semantic_logger/metrics/sidekiq_queues"
    autoload :SolidQueue, "rails_semantic_logger/metrics/solid_queue"
    autoload :SolidQueueQueues, "rails_semantic_logger/metrics/solid_queue_queues"
    autoload :Subscriber, "rails_semantic_logger/metrics/subscriber"

    # The subscribers that record the metrics of each Rails component, by the namespace of the events
    # they attach to.
    SUBSCRIBERS = {
      "ActionController" => :action_controller,
      "ActionView"       => :action_view,
      "ActiveRecord"     => :active_record,
      "ActiveJob"        => :active_job,
      "ActionMailer"     => :action_mailer,
      "ActiveStorage"    => :active_storage,
      "ActionCable"      => :action_cable,
      "Cache"            => :active_support,
      "SolidQueue"       => :solid_queue
    }.freeze

    # Attaches the subscribers that record the metrics of each Rails component, and reports the state of
    # Active Record's connection pools and of the Action Cable server. Called once, by the engine, unless
    # `config.rails_semantic_logger.metrics` is false. Attaching to a component loads none of it, so it
    # is safe for a component the application does not use.
    #
    # solid_queue: whether to record Solid Queue's metrics, which are recorded through its logger, a
    # Semantic Logger one only while Rails Semantic Logger replaces it, as the Sidekiq job metrics are
    # recorded only while Sidekiq's is.
    #
    # solid_queue_queues: whether to report the depth and latency of Solid Queue's queues, which read
    # the database (see SolidQueueQueues), when Solid Queue is loaded.
    def self.attach(solid_queue: true, solid_queue_queues: false)
      subscribers = solid_queue ? SUBSCRIBERS : SUBSCRIBERS.except("SolidQueue")
      subscribers.each { |subscriber, namespace| const_get(subscriber).attach_to(namespace) }
      ConnectionPools.attach
      ActionCableServer.attach
      SolidQueueQueues.attach if solid_queue_queues && defined?(::SolidQueue)
      @attached = true
    end

    # Whether the Rails metrics are recorded in this process: once the engine has attached them, as it
    # does unless `config.rails_semantic_logger.metrics` is false. Asked by the recorders that something
    # other than the engine attaches, such as Puma's plugin, so that the option turns them off too.
    def self.attached?
      @attached ? true : false
    end

    # Returns [Array<Class>] the recorders of the Rails metrics, each of which names the dimension keys
    # it records: the subscribers, the connection pools, the Action Cable server, the Solid Queue and
    # Sidekiq queues, Puma's thread pool, the request middleware, the Sidekiq and Delayed Job job
    # loggers, and the MongoDB commands.
    def self.recorders
      [
        RailsSemanticLogger::Rack::Metrics,
        *SUBSCRIBERS.keys.map { |subscriber| const_get(subscriber) },
        ConnectionPools,
        ActionCableServer,
        SolidQueueQueues,
        SidekiqQueues,
        Puma,
        RailsSemanticLogger::Sidekiq::JobLogger,
        RailsSemanticLogger::DelayedJob::JobLogger,
        Mongo
      ]
    end

    # Declares the dimension keys of the Rails metrics safe from SemanticLogger.sensitive_keys, which
    # Rails Semantic Logger fills from config.filter_parameters, and which match keys by substring: an
    # application that filters :name or :type would otherwise redact messaging.destination.name and
    # error.type, merging every series of a metric into one. Called by the engine before it creates the
    # appenders, since a metric appender keeps the redaction of what it already holds.
    def self.declare_dimension_keys
      SemanticLogger.safe_dimension_keys |= dimension_keys
    end

    # Returns [Array<String>] the dimension keys that the Rails metrics record.
    def self.dimension_keys
      recorders.flat_map { |recorder| recorder::DIMENSION_KEYS }.uniq
    end
  end
end
