module RailsSemanticLogger
  # The application code behind a log entry: the first frame that the application's backtrace cleaner
  # keeps, on the stack that led to the entry (.on_stack) or in an exception's backtrace (.in_backtrace).
  # It is the entry's call site (#call_site) only when Rails did not take over from the application
  # before reaching it: application code further out, such as an around_action, the application's Rack
  # middleware, a worker's middleware, or an Action Cable connection's around_command, did not cause what
  # Rails then logged.
  class ApplicationFrame
    # This gem's own code, which is never the application code behind an entry: lib/rails_semantic_logger/
    # and lib/rails_semantic_logger.rb, as Ruby loaded them.
    OWN_PATHS = ["#{File.dirname(__FILE__)}/", "#{File.dirname(__FILE__)}.rb"].freeze

    # Where Rails dispatches an action, and renders its template once the action has returned.
    ACTION_DISPATCH_PATHS = %w[
      /action_controller/metal/basic_implicit_render.rb /action_controller/metal/implicit_render.rb
    ].freeze

    # Where the router dispatches a request to its route, such as a controller's action, inside the Rack
    # middleware, the application's own included.
    ROUTER_PATH = "/action_dispatch/journey/router.rb".freeze

    # Where Active Job performs a job from its serialized form (Base.execute), as a worker does with a job
    # that it took from its queue, and as the inline and test adapters do.
    JOB_EXECUTION_PATH = "/active_job/execution.rb".freeze

    # Where an Action Cable connection dispatches a command that a client sent (#handle_channel_command),
    # such as to subscribe to a channel or to perform one of its actions, inside the connection's command
    # callbacks, such as an around_command.
    CABLE_COMMAND_PATH = "/action_cable/connection/base.rb".freeze

    # The name Rails gives the method of a compiled template, such as
    # "_app_views_orders_show_html_erb__1935574751676049736_7680", with numbers that change on every boot,
    # as matched by Rails' own backtrace cleaner's RENDER_TEMPLATE_PATTERN.
    COMPILED_TEMPLATE_METHOD = /\A_\w+_{2,3}\d+_\d+\z/

    # Returns [ApplicationFrame] the application code on the current call stack, skipping this gem's own
    # frames. The walk stops where Rails took over, since a frame beyond it is not the entry's call site.
    def self.on_stack(backtrace_cleaner)
      Thread.each_caller_location do |location|
        next if location.path.start_with?(*OWN_PATHS)
        return new(nil) if rails_took_over?(location)
        return new(location) if backtrace_cleaner.clean_frame(location)
      end
      new(nil)
    end

    # Returns [ApplicationFrame] the application code in the exception's backtrace, where it raised the
    # exception. The search stops where Rails took over, as for an exception that Rails raised while it
    # rendered an action's template.
    def self.in_backtrace(exception, backtrace_cleaner)
      (exception.backtrace_locations || []).each do |location|
        return new(nil) if rails_took_over?(location)
        return new(location) if backtrace_cleaner.clean_frame(location)
      end
      new(nil)
    end

    # Whether Rails, at this frame, takes over from the application's code to run code of its own: it
    # dispatches a request to its route, dispatches an action and renders its template once the action
    # has returned, performs a job from its serialized form, or dispatches a command that an Action Cable
    # client sent.
    def self.rails_took_over?(location)
      path = location.path.to_s
      path.end_with?(*ACTION_DISPATCH_PATHS) ||
        (path.end_with?(ROUTER_PATH) && base_label(location) == "serve") ||
        (path.end_with?(JOB_EXECUTION_PATH) && base_label(location) == "execute") ||
        (path.end_with?(CABLE_COMMAND_PATH) && base_label(location) == "handle_channel_command")
    end
    private_class_method :rails_took_over?

    # Returns [String|nil] the frame's method name. Rails 7.2 and 8.0 give the line with a SyntaxError
    # a frame that has none.
    def self.base_label(location)
      location.base_label if location.respond_to?(:base_label)
    end

    # A Thread::Backtrace::Location, or, in the backtrace of a SyntaxError that Rails wraps, a frame
    # that responds to #path and #lineno, and may have a #label and #base_label. nil when there is no
    # application frame, or Rails took over before it.
    attr_reader :location

    def initialize(location)
      @location = location
    end

    # Returns [Thread::Backtrace::Location|SemanticLogger::CallSite|nil] the entry's call site, or nil
    # when there is no application frame, or Rails took over before it. Another frame becomes a call
    # site with its path, line and label, as Semantic Logger records a location. A frame in a compiled
    # template has no label, since Rails names the template's method with numbers that change on
    # every boot.
    def call_site
      return if location.nil?

      compiled = COMPILED_TEMPLATE_METHOD.match?(self.class.base_label(location).to_s)
      return location if location.is_a?(Thread::Backtrace::Location) && !compiled

      label = location.label&.to_s if !compiled && location.respond_to?(:label)
      SemanticLogger::CallSite.new(path: -location.path.to_s, line: location.lineno.to_i, label: label && -label)
    end
  end
end
