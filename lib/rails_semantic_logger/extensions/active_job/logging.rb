# Replaces the positional tags that Active Job gives every entry logged while a job performs with
# named tags. It leaves Active Job's logger as it is: on Rails 8.2 ActiveJob::Logging holds the logger
# itself, so defining a logger on it would replace the one that the engine gave Active Job.
require "active_job/logging"

module ActiveJob
  module Logging
    # Tags every entry logged while the job performs, those that the job logs itself included, with the
    # named tags `job_class` and `job_id`, the names of the payload of Active Job's own entries, where
    # Rails tags them with the positional tags "ActiveJob", the class, and the id.
    undef_method :perform_now
    def perform_now
      tag_logger(job_class: self.class.name, job_id: job_id) { super }
    end

    private

    undef_method :tag_logger
    def tag_logger(*tags, &)
      if logger.respond_to?(:tagged)
        logger.tagged(*tags, &)
      else
        yield
      end
    end
  end
end
