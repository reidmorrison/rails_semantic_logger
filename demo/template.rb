# Rails application template that builds the Rails Semantic Logger demo app (demo/Dockerfile runs it):
#
#   rails new demo -m demo/template.rb
#
# It adds Rails Semantic Logger from this checkout, runs its observability generator just as a user
# would, then adds the demo's endpoints, job and traffic tasks. The demo then always matches what
# the generator writes, and doubles as its end-to-end test.

# Semantic Logger 6.0.0 is not released yet. Until it is, take it from its main branch (see the Gemfile).
gem "semantic_logger", github: "reidmorrison/semantic_logger", branch: "main"
gem "rails_semantic_logger", path: File.expand_path("..", __dir__)

# Runs the demo's jobs, as a Rails 8 application does in production, so that the Jobs dashboard's Solid
# Queue panels have data to show.
gem "solid_queue"

# Every log entry carries the request id, the user that the traffic tasks claim to be, and the trace id
# of the W3C traceparent header that they send, as a proxy or a tracing agent would, so that a log
# search can follow one request, one user, or one trace. Semantic Logger sends the trace_id named tag
# as the trace of the entry.
environment <<~RUBY
  config.log_tags = {
    request_id: :request_id,
    user_id:    ->(request) { request.headers["X-Demo-User"] },
    trace_id:   ->(request) { request.headers["traceparent"].to_s.split("-")[1] }
  }
RUBY

environment(<<~RUBY, env: "development")
  # The demo runs in Compose, where the traffic service calls the app by its service name.
  config.hosts << "app"

  # Cache in memory, so that the cache panels have reads, hits and misses to show.
  config.cache_store = :memory_store

  # Report strict loading violations, rather than raise, for the Database dashboard.
  config.active_record.action_on_strict_loading_violation = :log
RUBY

# The demo's routes and controllers: a fast list, a slow report and a checkout that fails.
def add_demo_endpoints
  route <<~RUBY
    resources :orders, only: %i[index show]
    resources :reports, only: :show
    get "checkout", to: "checkouts#show"
  RUBY

  file "app/controllers/orders_controller.rb", <<~RUBY
    # A fast list, cached for a few seconds, and a lookup that is a 404 for a missing order.
    class OrdersController < ApplicationController
      STATUSES = %w[open paid shipped].freeze

      def index
        status = STATUSES.include?(params[:status]) ? params[:status] : "open"
        orders = Rails.cache.fetch(["orders", status], expires_in: 5.seconds) do
          Order.where(status: status).order(:id).limit(20).to_a
        end
        logger.info("Listed orders", count: orders.size, filter: {status: status, limit: 20})
        render json: orders
      end

      def show
        render json: Order.find(params[:id])
      end
    end
  RUBY

  file "app/controllers/reports_controller.rb", <<~RUBY
    # A slow endpoint: builds a report inside a measure block, which logs its duration and records the
    # demo.report.duration metric, then stores it in the background.
    class ReportsController < ApplicationController
      def show
        report = logger.measure_info(
          "Built report",
          metric:  "demo.report.duration",
          payload: {report: {id: params[:id], kind: "sales"}}
        ) do
          sleep(rand(0.1..0.6))
          {id: params[:id], rows: rand(10..100)}
        end
        ReportJob.perform_later(params[:id].to_i)
        render json: report
      end
    end
  RUBY

  file "app/controllers/checkouts_controller.rb", <<~RUBY
    # One checkout in ten, or each with ?fail=1, raises, giving a 500. The others mail a receipt (see OrderMailer).
    class CheckoutsController < ApplicationController
      class PaymentGatewayTimeout < StandardError; end

      def show
        raise PaymentGatewayTimeout, "Payment gateway did not answer within 2 seconds" if params[:fail] == "1" || rand < 0.1

        order = {id: rand(1..200), items: rand(1..5)}
        logger.info("Checked out", order: order)
        OrderMailer.with(order_id: order[:id], busy: params[:mail] == "busy").receipt.deliver_later
        render json: {status: "paid"}
      end
    end
  RUBY
end

# The endpoints that show each database problem on the Database dashboard: N+1 queries, queries that
# fail, and a connection pool that runs out.
def add_demo_database_endpoints
  route <<~RUBY
    get "invoices", to: "invoices#index"
    get "signup", to: "signups#show"
    get "totals", to: "totals#show"
  RUBY

  file "app/controllers/invoices_controller.rb", <<~RUBY
    # N+1 queries: loads the customer of each order on its own. Strict loading reports each one.
    class InvoicesController < ApplicationController
      def index
        orders = Order.strict_loading.order(:id).limit(5)
        render json: orders.map { |order| {id: order.id, customer: order.customer.name} }
      end
    end
  RUBY

  file "app/controllers/signups_controller.rb", <<~RUBY
    # A query that fails: one signup in five, or every one with ?taken=1, uses an email that is taken,
    # which the database refuses. Any other email may be taken too, once enough customers signed up.
    class SignupsController < ApplicationController
      def show
        number = params[:taken] == "1" || rand < 0.2 ? 1 : rand(1..1000)
        Customer.create!(name: "Customer \#{number}", email: "customer-\#{number}@example.com")
        render json: {status: "created"}
      rescue ActiveRecord::RecordNotUnique => e
        # Logged with its exception, which the Database dashboard's link to the logs finds.
        logger.warn("Email is taken", e)
        render json: {status: "taken"}, status: :conflict
      end
    end
  RUBY

  file "app/controllers/totals_controller.rb", <<~RUBY
    # Uses more connections than the pool has: each thread keeps one while it waits, so the others wait
    # for a connection.
    class TotalsController < ApplicationController
      THREADS = 8

      def show
        # Not in the executor, as Rails does not reload the code until this request ends: a thread that
        # waited for a reload to start would never end, nor would this request, which waits for it.
        threads = Array.new(THREADS) { Thread.new { total } }
        render json: {total: threads.map(&:value).first}
      end

      private

      def total
        Order.with_connection do
          sum = Order.sum(:total)
          sleep(0.3)
          sum
        end
      end
    end
  RUBY
end

# Stores files with Active Storage, on the Disk service that `rails new` configures for development, so
# that the Rails dashboard's Active Storage panels have operations to show, and one that fails.
def add_demo_files
  rails_command "active_storage:install"

  environment(<<~RUBY, env: "development")
    # The demo stores only text files, so it needs no variants, nor libvips, which the image lacks and
    # which Active Storage would otherwise warn of each time the app starts.
    config.active_storage.variant_processor = :disabled
  RUBY

  route <<~RUBY
    get "files", to: "files#show"
  RUBY

  file "app/controllers/files_controller.rb", <<~RUBY
    # Uploads a file, downloads it, checks that it exists, and deletes it. One request in ten, or every
    # one with ?missing=1, first downloads a file that is not stored, which raises.
    class FilesController < ApplicationController
      def show
        if params[:missing] == "1" || rand < 0.1
          ActiveStorage::Blob.service.download("missing-\#{SecureRandom.base36}")
        end

        blob = ActiveStorage::Blob.create_and_upload!(
          io: StringIO.new("Report \#{rand(1..1000)}\\n" * rand(1..500)), filename: "report.txt",
          content_type: "text/plain"
        )
        bytes  = blob.download.bytesize
        exists = blob.service.exist?(blob.key)
        blob.purge
        render json: {bytes: bytes, exists: exists}
      rescue ActiveStorage::FileNotFoundError => e
        # Logged with its exception, which the Rails dashboard's link to the logs finds.
        logger.warn("File is missing", e)
        render json: {status: "missing"}, status: :not_found
      end
    end
  RUBY
end

# The controller events of the Rails dashboard: an exception that rescue_from handles, a before_action
# that halts the request with a redirect, and redirects to another host or to a path relative URL,
# which Rails reports through Active Support's notifications rather than raise.
#
# Rails 8.1 logs a CSRF failure itself, rather than report it through a notification as Rails 8.2 does,
# so the demo, on Rails 8.1, records no rails.action_controller.csrf_events.
def add_demo_controller_events
  environment(<<~RUBY, env: "development")
    # Report redirects to another host, or to a path relative URL, rather than raise, for the Rails
    # dashboard's unsafe redirects.
    config.action_controller.action_on_open_redirect = :notify
    config.action_controller.action_on_path_relative_redirect = :notify
  RUBY

  route <<~RUBY
    get "account", to: "accounts#show"
    get "account/return", to: "accounts#return_to"
  RUBY

  file "app/controllers/accounts_controller.rb", <<~RUBY
    # One account request in five, or every one with ?signed_out=1, is redirected to sign in by a
    # before_action, which halts it. One in ten of the others, or every one with ?locked=1, finds the
    # account locked, which rescue_from handles, giving a 423. /account/return redirects to where its
    # ?to= parameter says, which may be another host or a path relative URL.
    class AccountsController < ApplicationController
      class AccountLocked < StandardError; end

      before_action :require_sign_in, only: :show
      rescue_from AccountLocked, with: :locked

      def show
        raise AccountLocked, "Account is locked after too many sign in attempts" if params[:locked] == "1" || rand < 0.1

        render json: {user: request.headers["X-Demo-User"]}
      end

      def return_to
        redirect_to params[:to].presence || "/orders"
      end

      private

      def require_sign_in
        redirect_to "/orders" if params[:signed_out] == "1" || rand < 0.2
      end

      def locked
        render json: {status: "locked"}, status: :locked
      end
    end
  RUBY
end

# Mails a receipt for each checkout, from a job, through a delivery method that stands in for a mail
# server a few milliseconds away, which is busy for one delivery in twenty, and for every one to
# busy.example.com, so that the Rails dashboard's mail panels have deliveries to show, and failures.
def add_demo_mail
  initializer "demo_mail_delivery.rb", <<~RUBY
    # Delivers the demo's mail nowhere, as a mail server a few milliseconds away would, except one in
    # twenty, and every one to busy.example.com, that the server is too busy to take.
    class DemoMailDelivery
      class MailServerBusy < StandardError; end

      attr_accessor :settings

      def initialize(settings)
        @settings = settings
      end

      def deliver!(mail)
        sleep(rand(0.01..0.08))
        return unless rand < 0.05 || mail.to.to_a.any? { |address| address.end_with?("@busy.example.com") }

        raise MailServerBusy, "Mail server is busy, try again later"
      end
    end

    # Not ActionMailer::Base itself, which must not load while the application boots.
    ActiveSupport.on_load(:action_mailer) { add_delivery_method :demo, DemoMailDelivery }
  RUBY

  environment(<<~RUBY, env: "development")
    # Deliver mail through the demo's own delivery method.
    config.action_mailer.delivery_method = :demo
  RUBY

  # Raise a failed delivery, as production does, so that the mail panels count it as an error.
  gsub_file "config/environments/development.rb", "config.action_mailer.raise_delivery_errors = false",
            "config.action_mailer.raise_delivery_errors = true"
  raise "config/environments/development.rb does not set raise_delivery_errors" unless
    File.read("config/environments/development.rb").include?("raise_delivery_errors = true")

  file "app/mailers/order_mailer.rb", <<~RUBY
    # Mails the receipt of an order, from a job, to one of the customers, or with busy: true to an address
    # at busy.example.com, whose mail server is too busy to take it (see DemoMailDelivery).
    class OrderMailer < ApplicationMailer
      def receipt
        @order_id = params[:order_id]
        email     = params[:busy] ? "customer@busy.example.com" : "customer-\#{rand(1..25)}@example.com"
        mail(to: email, subject: "Your receipt for order \#{@order_id}")
      end
    end
  RUBY

  file "app/views/order_mailer/receipt.text.erb", <<~ERB
    Thank you for your order <%= @order_id %>. It ships within two days.
  ERB
end

# A job that Active Job continues step by step: its last step is isolated, so Active Job interrupts the
# job after the steps before it, and resumes it in an execution of its own, for the Jobs dashboard's
# continuations.
def add_demo_import_job
  route <<~RUBY
    get "imports", to: "imports#create"
  RUBY

  file "app/controllers/imports_controller.rb", <<~RUBY
    # Starts an import in the background.
    class ImportsController < ApplicationController
      def create
        import_id = rand(1..1000)
        ImportJob.perform_later(import_id)
        render json: {import_id: import_id}, status: :accepted
      end
    end
  RUBY

  file "app/jobs/import_job.rb", <<~RUBY
    # Fetches an import, processes its rows from a cursor, then publishes it in an execution of its own.
    class ImportJob < ApplicationJob
      include ActiveJob::Continuable

      ROWS = 20

      queue_as :imports
      self.resume_options = {wait: 1.second}

      def perform(import_id)
        step :fetch do
          sleep(rand(0.02..0.1))
        end

        step :process_rows, start: 0 do |step|
          (step.cursor...ROWS).each do
            sleep(rand(0.002..0.01))
            step.advance!
          end
        end

        # Isolated: Active Job interrupts the job before this step, and resumes it to run it.
        step :publish, isolated: true do
          logger.info("Published import", import_id: import_id)
        end
      end
    end
  RUBY
end

# A job that is sometimes retried and sometimes fails for good, and the customers and their orders.
def add_demo_job
  file "app/jobs/report_job.rb", <<~RUBY
    # Stores a report. One attempt in five fails and is retried, and every tenth report fails for good,
    # so the job dashboard shows retries and failures.
    class ReportJob < ApplicationJob
      class ReportStoreUnavailable < StandardError; end
      class EmptyReport < StandardError; end

      queue_as :reports
      retry_on ReportStoreUnavailable, wait: 1.second, attempts: 3

      def perform(report_id)
        logger.measure_info("Stored report", payload: {report_id: report_id}) do
          sleep(rand(0.05..0.3))
          raise EmptyReport, "Report \#{report_id} has no rows" if (report_id % 10).zero?
          raise ReportStoreUnavailable, "Report store unavailable" if rand < 0.2
        end
      end
    end
  RUBY

  append_to_file "db/seeds.rb", <<~RUBY
    if Order.none?
      customers = Array.new(25) do |i|
        Customer.create!(name: "Customer \#{i + 1}", email: "customer-\#{i + 1}@example.com")
      end
      200.times do |i|
        Order.create!(customer: customers.sample, status: %w[open paid shipped].sample, total: rand(5.0..500.0).round(2), items: rand(1..5))
      end
    end
  RUBY
end

# Runs the jobs with Solid Queue, in a database of its own as a Rails 8 application does in production,
# from a supervisor that Puma starts beside the app, so that the app's container runs them too, and
# reports the depth of its queues.
def add_solid_queue
  generate "solid_queue:install"

  gsub_file "config/database.yml", <<~YAML, <<~YAML
    development:
      <<: *default
      database: storage/development.sqlite3
  YAML
    development:
      primary:
        <<: *default
        database: storage/development.sqlite3
      queue:
        <<: *default
        database: storage/development_queue.sqlite3
        migrations_paths: db/queue_migrate
  YAML
  raise "config/database.yml has no development database to add the queue to" unless
    File.read("config/database.yml").include?("development_queue")

  environment(<<~RUBY, env: "development")
    # Run the jobs with Solid Queue, and report how many wait in each queue, for the Jobs dashboard.
    config.active_job.queue_adapter = :solid_queue
    config.solid_queue.connects_to = {database: {writing: :queue}}
    config.rails_semantic_logger.solid_queue_queue_depth = true
  RUBY

  append_to_file "config/puma.rb", <<~RUBY

    # Run the Solid Queue supervisor beside the app, which then shares its release (service.version).
    plugin :solid_queue
  RUBY
end

# The demo:traffic, demo:spike, demo:errors and demo:connections tasks.
def add_demo_traffic_tasks
  copy_file File.expand_path("files/lib/tasks/demo.rake", __dir__), "lib/tasks/demo.rake"
end

after_bundle do
  generate "rails_semantic_logger:observability"
  generate :model, "Customer", "name:string", "email:string:uniq", "--no-test-framework"
  generate :model, "Order", "customer:references", "status:string", "total:decimal{10,2}", "items:integer",
           "--no-test-framework"
  add_demo_endpoints
  add_demo_database_endpoints
  add_demo_files
  add_demo_controller_events
  add_demo_mail
  add_demo_import_job
  add_demo_job
  add_solid_queue
  add_demo_traffic_tasks
end
