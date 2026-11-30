module RailsSemanticLogger
  module Rack
    # How long a request waited, such as for a free thread, between the proxy in front of the
    # application server and the application, from the time that the proxy set in a header.
    #
    # A client can send these headers too, so the proxy must overwrite them.
    #
    # Knows: the headers that proxies set, and the formats of their times.
    class RequestQueue
      # In order of preference, as Rack names the headers X-Request-Start and X-Queue-Start.
      HEADERS = %w[HTTP_X_REQUEST_START HTTP_X_QUEUE_START].freeze

      # A time since the epoch, such as "1796002794194" or, as NGINX and Apache write it, "t=1796002794.194".
      TIME = /\A\s*(?:t=)?(\d+(?:\.\d+)?)\s*\z/

      # How many of each unit that proxies use are in a second: seconds, milliseconds and microseconds.
      UNITS = [1, 1_000, 1_000_000].freeze

      # The waits that are plausible, in seconds. A time in the future or a longer wait, such as that of
      # a clock that is wrong, is ignored. It is far shorter than the time between the same number read
      # in two units, so it also tells the unit.
      PLAUSIBLE = (0..3600)

      # now: the time that the request reached the application, in seconds since the epoch.
      def initialize(env, now: ::Process.clock_gettime(::Process::CLOCK_REALTIME))
        @env = env
        @now = now
      end

      # Returns [Float] how long the request waited, in milliseconds, or nil when no header has a valid
      # and plausible time.
      def duration_ms
        HEADERS.each do |header|
          wait = wait(@env[header])
          return wait * 1000 if wait
        end
        nil
      end

      private

      # The wait since the time in the header, in seconds, in whichever unit makes it plausible.
      def wait(value)
        time = value && value[TIME, 1]
        return unless time

        UNITS.map { |unit| @now - (time.to_f / unit) }.find { |wait| PLAUSIBLE.cover?(wait) }
      end
    end
  end
end
