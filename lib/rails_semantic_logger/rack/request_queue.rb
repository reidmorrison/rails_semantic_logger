module RailsSemanticLogger
  module Rack
    # How long a request waited, such as for a free thread, between the proxy in front of the
    # application server and the application, from the time that the proxy set in a header. It leaves
    # out the time that Puma waited for a slow client to send the body, before it queued the request
    # for a thread, as Puma's documentation advises.
    #
    # A client can send these headers too, so the proxy must overwrite them.
    #
    # Knows: the headers that proxies set, the formats of their times, and how long Puma waited for the
    # body.
    class RequestQueue
      # In order of preference, as Rack names the headers X-Request-Start and X-Queue-Start.
      HEADERS = %w[HTTP_X_REQUEST_START HTTP_X_QUEUE_START].freeze

      # HAProxy must send "%[date(0,ms)]": the microseconds of "%[date()]%[date_us()]" have no leading
      # zeros, so its unit is ambiguous.
      #
      # A time since the epoch, such as "1796002794194" or, as NGINX and Apache write it, "t=1796002794.194".
      TIME = /\A\s*(?:t=)?(\d+(?:\.\d+)?)\s*\z/

      # How long Puma waited for the request's body, in milliseconds. No header can set it: their names
      # start with HTTP_.
      BODY_WAIT = "puma.request_body_wait".freeze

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
        wait = HEADERS.lazy.filter_map { |header| wait(@env[header]) }.first
        [(wait * 1000) - body_wait_ms, 0.0].max if wait
      end

      private

      # The wait since the time in the header, in seconds, in whichever unit makes it plausible.
      def wait(value)
        # A server may give a header that is not valid UTF-8 as UTF-8, which a Regexp refuses.
        time = value[TIME, 1] if value&.valid_encoding?
        return unless time

        UNITS.map { |unit| @now - (time.to_f / unit) }.find { |wait| PLAUSIBLE.cover?(wait) }
      end

      # Zero under any server but Puma, and for a request whose body Puma did not have to wait for.
      def body_wait_ms
        wait = @env[BODY_WAIT]
        wait.is_a?(Numeric) ? wait : 0
      end
    end
  end
end
