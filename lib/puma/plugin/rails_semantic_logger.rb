require "puma/plugin"

# Puma's plugin for Rails Semantic Logger, enabled in config/puma.rb:
#
#   plugin :rails_semantic_logger
#
# Reports the state of Puma's thread pool as metrics (see RailsSemanticLogger::Metrics::Puma), from Puma's
# own process once it has booted: the single process, or in cluster mode the master, which holds the
# readings of its workers. Again once a phased restart has booted its new workers. A process that has not
# loaded Rails Semantic Logger, such as a cluster's master that does not preload the application, reports
# nothing.
Puma::Plugin.create do
  def start(launcher)
    events = launcher.events
    # Puma 7 renamed on_booted to after_booted.
    hook   = events.respond_to?(:after_booted) ? :after_booted : :on_booted
    events.public_send(hook) do
      RailsSemanticLogger::Metrics::Puma.attach(launcher) if defined?(RailsSemanticLogger::Metrics)
    end
  end
end
