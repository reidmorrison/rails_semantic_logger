require "active_support/log_subscriber"

# This subscriber is a reimplementation of Rails' own ActionDispatch::LogSubscriber that emits
# structured (message + payload) log entries instead of formatted text. When Rails changes its
# subscriber, those changes must be brought across here. Compare against the upstream source for
# each supported Rails version:
#
#   Rails 8.2: https://github.com/rails/rails/blob/main/actionpack/lib/action_dispatch/log_subscriber.rb
#   Rails 8.1: https://github.com/rails/rails/blob/8-1-stable/actionpack/lib/action_dispatch/log_subscriber.rb
#   Rails 8.0: https://github.com/rails/rails/blob/8-0-stable/actionpack/lib/action_dispatch/log_subscriber.rb
#   Rails 7.2: https://github.com/rails/rails/blob/7-2-stable/actionpack/lib/action_dispatch/log_subscriber.rb
#
# Rails 8.1 also names the fields of its event in:
#
#   https://github.com/rails/rails/blob/8-1-stable/actionpack/lib/action_dispatch/structured_event_subscriber.rb
#
module RailsSemanticLogger
  module ActionDispatch
    class LogSubscriber < ::ActiveSupport::LogSubscriber
      include RailsSemanticLogger::SilencedBelowLevel

      # A redirect declared in the routes, such as `get "/old", to: redirect("/new")`, which no
      # controller serves. Rails logs three lines at :info: "Redirected to" with the location, on
      # Rails 8.1+ with verbose_redirect_logs a "↳" line with where the routes declare the redirect,
      # and "Completed" with the status and the duration. They are one entry here, named as Action
      # Controller's entry of a `redirect_to`, so that a search for redirects finds both, with the
      # fields that Rails' structured event names.
      #
      # Where the routes declare the redirect is the entry's call site, as the source of a `redirect_to`
      # is, recorded at any level, since Rails captures it only while verbose_redirect_logs is on, as
      # the routes are drawn.
      #
      # A redirect whose block raised redirected nowhere: Rails sets its status and location only once
      # the block has returned, and the exception is logged as the request fails, so it logs nothing.
      def redirect(event)
        return unless logger.info?

        payload = event.payload
        return if payload[:exception]

        status  = payload[:status]
        fields  = {
          location:    payload[:location],
          status:      status,
          status_name: ::Rack::Utils::HTTP_STATUS_CODES[status]
        }
        call_site = SemanticLogger::CallSite.parse(payload[:source_location])
        # A source that is not a backtrace line, which only another caller of the event gives, stays
        # in the payload, as Rails logs it.
        fields[:source_location] = payload[:source_location] if payload[:source_location] && call_site.nil?

        logger.info(message: "Redirected to", payload: fields.compact, duration: event.duration,
                    call_site: call_site || false)
      end

      private

      # The logger of Action Controller, which Rails 8.2's own subscriber logs through too: a route
      # redirect is answered by the router, in place of a controller. Looked up on each event, so that
      # nothing is loaded at boot.
      def logger
        ::ActionController::Base.logger
      end

      # Rails logs its redirect at :info.
      def log_level_of(_name)
        :info
      end
    end
  end
end
