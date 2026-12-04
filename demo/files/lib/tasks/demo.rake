require "net/http"
require "securerandom"

# Sends requests to the demo app over HTTP, as users would, from outside the app's process. It does
# not load the app, so it adds no log entries or metrics of its own.
class DemoTraffic
  # The endpoints of a steady mix, each with its share of the requests.
  MIX = [
    [35, -> { "/orders?status=#{%w[open paid shipped].sample}" }],
    [15, -> { "/orders/#{rand(1..220)}" }],
    [10, -> { "/reports/#{rand(1..50)}" }],
    [10, -> { "/checkout" }],
    [5, -> { "/invoices" }],
    [5, -> { "/signup" }],
    [5, -> { "/files" }],
    [5, -> { "/account" }],
    [5, -> { "/account/return?to=#{RETURN_TO.sample}" }],
    [5, -> { "/imports" }]
  ].freeze

  # Where /account/return redirects to: a path of the app, another host, or a path relative URL, the
  # last two of which Rails reports as unsafe redirects.
  RETURN_TO = %w[%2Forders https%3A%2F%2Fsign-in.example.com%2F orders%3Fstatus%3Dpaid].freeze

  def initialize(url: ENV.fetch("APP_URL", "http://localhost:3300"))
    @uri = URI(url)
  end

  # A steady mix of requests, for `seconds`, or until stopped when it is 0.
  def steady(seconds:)
    deadline = seconds.zero? ? nil : Time.now + seconds
    until deadline && Time.now > deadline
      get(pick)
      sleep(rand(0.05..0.3))
    end
  end

  # A burst of concurrent requests, so that the request rate and latency move together.
  def spike(threads: 20, requests: 25)
    Array.new(threads) { Thread.new { requests.times { get(pick) } } }.each(&:join)
  end

  # A burst of failing checkouts, for the errors panels and a log search that finds the cause, of
  # signups whose email is taken, for the failed queries, of downloads of files that are not stored,
  # for the Active Storage errors, of receipts that the mail server is too busy to take, for the mail
  # errors, and of locked accounts, for the exceptions that rescue_from handles.
  def errors(count: 40)
    count.times do
      get("/checkout?fail=1")
      get("/signup?taken=1")
      get("/files?missing=1")
      get("/checkout?mail=busy")
      get("/account?locked=1")
    end
  end

  # Keeps every connection in use, with threads waiting for one, for `seconds`: longer than the 10
  # seconds between the readings of the connection pool, so that some readings see it.
  def connections(threads: 3, seconds: 40)
    deadline = Time.now + seconds
    load     = lambda do
      while Time.now < deadline
        get("/totals")
        sleep(0.05) # Do not spin while the app cannot be reached.
      end
    end
    Array.new(threads) { Thread.new(&load) }.each(&:join)
  end

  private

  def pick
    roll = rand(100)
    MIX.each do |share, path|
      return path.call if roll < share

      roll -= share
    end
  end

  # Sends the headers that a proxy in front of the app would: the W3C traceparent, and the time that
  # the proxy received the request, a few milliseconds before it reached the app, as NGINX writes it.
  def get(path)
    Net::HTTP.start(@uri.host, @uri.port, open_timeout: 5) do |http|
      http.get(path, "X-Demo-User"     => "user-#{rand(1..25)}",
                     "traceparent"     => "00-#{SecureRandom.hex(16)}-#{SecureRandom.hex(8)}-01",
                     "X-Request-Start" => format("t=%.3f", Time.now.to_f - rand(0.001..0.02)))
    end
  rescue SystemCallError, SocketError, IOError, Net::OpenTimeout, Net::ReadTimeout => e
    warn("#{path}: #{e.class}: #{e.message}")
  end
end

namespace :demo do
  desc "Send a steady mix of requests to the demo app (DURATION=0 runs until stopped)"
  task :traffic do
    DemoTraffic.new.steady(seconds: Integer(ENV.fetch("DURATION", "0")))
  end

  desc "Send a burst of concurrent requests to the demo app"
  task :spike do
    DemoTraffic.new.spike
  end

  desc "Send a burst of failing checkouts, signups, file downloads, mail and accounts to the demo app"
  task :errors do
    DemoTraffic.new.errors
  end

  desc "Use up the demo app's database connections for 40 seconds"
  task :connections do
    DemoTraffic.new.connections
  end
end
