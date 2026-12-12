require "mongoid/config"

module Mongoid
  module Config
    private

    # Mongoid's load_configuration sets the level of Mongo::Logger.logger (and outside Rails that of
    # Mongoid.logger) to Mongoid's, which would give a Semantic Logger logger a level of its own.
    # Keep the levels that the application gives them.
    undef_method :set_log_levels if private_method_defined?(:set_log_levels)
    def set_log_levels
    end
  end
end
