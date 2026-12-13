require_relative "../test_helper"
require "ripper"
require "generators/rails_semantic_logger/observability/observability_generator"

class ObservabilityGeneratorTest < Rails::Generators::TestCase
  tests RailsSemanticLogger::Generators::ObservabilityGenerator
  destination File.expand_path("../../tmp/generators", __dir__)

  # The filter that each query of a table has, beside its service.
  PROCESS_FILTER =
    "(${process:sqlstring} = 'all' OR ResourceAttributes['service.instance.id'] = ${process:sqlstring})".freeze

  # The metrics that a dashboard's process menu need not read, as each is recorded only in the processes
  # that record the other, which the menu reads.
  RECORDED_WITH = {
    # Active Record's processes report their connection pools.
    "db.client.connection.limit"                    => "db.client.connection.count",
    "db.client.connection.pending_requests"         => "db.client.connection.count",
    "rails.active_record.strict_loading_violations" => "db.client.connection.count",
    "rails.active_record.transaction.duration"      => "db.client.connection.count",
    # Puma's plugin reports the whole thread pool at once.
    "puma.thread_pool.thread.limit"                 => "puma.thread_pool.thread.count",
    "puma.thread_pool.pending_requests"             => "puma.thread_pool.thread.count",
    # A process that serves WebSockets has loaded Action Cable, which then reports its server.
    "rails.action_cable.subscriptions"              => "rails.action_cable.connection.count",
    "rails.action_cable.worker_pool.pending_tasks"  => "rails.action_cable.connection.count",
    "rails.action_cable.worker_pool.thread.count"   => "rails.action_cable.connection.count",
    "rails.action_cable.worker_pool.thread.limit"   => "rails.action_cable.connection.count",
    # Enqueuing a job is timed, whether it is sent or fails.
    "messaging.client.sent.messages"                => "messaging.client.operation.duration",
    # Active Job retries, gives up on, or discards a job while it performs it.
    "rails.active_job.retries"                      => "messaging.process.duration",
    "rails.active_job.exhausted_retries"            => "messaging.process.duration",
    "rails.active_job.discards"                     => "messaging.process.duration",
    # A continuable job is interrupted, resumed, and runs its steps while Active Job performs it.
    "rails.active_job.interrupts"                   => "messaging.process.duration",
    "rails.active_job.resumes"                      => "messaging.process.duration",
    "rails.active_job.step.duration"                => "messaging.process.duration",
    # A controller rescues, halts and redirects while it processes its action.
    "rails.action_controller.rescued_exceptions"    => "rails.action_controller.process_action.duration",
    "rails.action_controller.halted_callbacks"      => "rails.action_controller.process_action.duration",
    "rails.action_controller.redirects"             => "rails.action_controller.process_action.duration",
    "rails.action_controller.unsafe_redirects"      => "rails.action_controller.process_action.duration",
    # A mail is delivered by the process that builds it, as MessageDelivery builds it to deliver it.
    "rails.action_mailer.delivery.duration"         => "rails.action_mailer.process.duration",
    # Solid Queue's supervisor reads its queues, and times its own operations, as its workers do.
    "solid_queue.queue.depth"                       => "solid_queue.operation.duration",
    "solid_queue.queue.latency"                     => "solid_queue.operation.duration",
    # Semantic Logger's internal metrics are recorded together, by each process that sends them.
    "semantic_logger.log.queue.size"                => "semantic_logger.log.processed",
    "semantic_logger.log.queue.capacity"            => "semantic_logger.log.processed"
  }.freeze

  DEVELOPMENT = <<~RUBY.freeze
    Rails.application.configure do
      config.enable_reloading = true
    end
  RUBY

  setup do
    prepare_destination
    write("config/environments/development.rb", DEVELOPMENT)
    write("config/environments/production.rb", DEVELOPMENT)
  end

  # Leaves no application behind in tmp/.
  teardown { FileUtils.rm_rf(destination_root) }

  test "writes the stack and the traffic task" do
    run_generator

    assert_file "compose.observability.yml", /^services:$/
    assert_file "observability/otel-collector.yaml"
    assert_file "observability/grafana/provisioning/datasources/clickhouse.yaml"
    assert_file "observability/grafana/provisioning/dashboards/semantic_logger.yaml"
    assert_file "lib/tasks/semantic_logger.rake", /task traffic: :environment/
  end

  test "pins every image of the stack" do
    run_generator

    assert_file "compose.observability.yml" do |compose|
      images = compose.scan(/^\s+image: (\S+)$/).flatten

      assert_equal 3, images.size
      images.each { |image| assert_match(/:\d+(\.\d+)+\z/, image) }
    end
  end

  # Grafana logs an error for each kind of provisioning whose directory is missing, such as alerting, so
  # the stack mounts each directory that it writes over the image's own, and keeps the image's others.
  test "mounts each Grafana provisioning directory that it writes, and keeps the image's others" do
    run_generator

    volumes = YAML.load_file(destination_path("compose.observability.yml")).dig("services", "grafana", "volumes")
    written = Dir[destination_path("observability/grafana/provisioning/*")].map { |path| File.basename(path) }

    assert_equal %w[dashboards datasources], written.sort
    written.each do |name|
      assert_includes volumes, "./observability/grafana/provisioning/#{name}:/etc/grafana/provisioning/#{name}:ro"
    end
    assert_empty volumes.grep(%r{:/etc/grafana/provisioning/?(?::|\z)})
  end

  test "queries every dashboard panel through the provisioned data source" do
    run_generator

    datasource     = File.read(destination_path("observability/grafana/provisioning/datasources/clickhouse.yaml"))
    datasource_uid = datasource[/uid: (\S+)/, 1]
    dashboards     = Dir[destination_path("observability/grafana/dashboards/*.json")]

    assert_equal %w[database.json jobs.json logs.json metrics.json overview.json rails.json semantic_logger.json],
                 dashboards.map { |path| File.basename(path) }.sort
    dashboards.each do |path|
      panels = JSON.parse(File.read(path)).fetch("panels").reject { |panel| panel["type"] == "row" }

      refute_empty panels, path
      panels.each do |panel|
        panel.fetch("targets").each do |target|
          assert_equal datasource_uid, target.dig("datasource", "uid"), "#{path}: #{panel['title']}"
          assert_includes target.fetch("rawSql"), "${service:sqlstring}", "#{path}: #{panel['title']}"
        end
      end
    end
  end

  # A value of zero, such as an action that sent no queries, is in no positive bucket of its histogram.
  test "counts the zeros in every percentile" do
    run_generator

    queries     = dashboard_panels.flat_map { |panel| panel.fetch("targets", []) }.map { |target| target["rawSql"] }
    percentiles = queries.select { |sql| sql.include?("ExactWeighted") }

    refute_empty percentiles
    percentiles.each do |sql|
      assert_includes sql, "ARRAY JOIN arrayPushFront(PositiveBucketCounts, ZeroCount) AS c, " \
                           "arrayEnumerate(arrayPushFront(PositiveBucketCounts, ZeroCount)) AS i\n"
      assert_includes sql, "if(i = 1, 0, pow(2, (PositiveOffset + i - 2 + 0.5) * pow(2, -Scale)))"
    end
  end

  # The metrics are sent every 10 seconds, so a panel that aggregates them per interval needs an interval
  # that holds whole exports. A shorter one would divide 10 seconds of them by less, would leave out of
  # some intervals the reading of a process, whose latest or highest readings a panel of an up-down counter
  # or a gauge takes (argMax, argMaxIf, max or maxIf) to add or compare them across processes, and would
  # hold an export in one interval and none in the next, so that a percentile or a share would come from a
  # varying part of the data. A table that aggregates the whole time range has no interval.
  test "gives every panel that aggregates the metrics per interval an interval longer than the one between them" do
    run_generator

    queries = ->(panel) { panel.fetch("targets", []).map { |target| target["rawSql"] } }
    panels  = dashboard_panels.select do |panel|
      queries.call(panel).any? { |sql| sql.include?("FROM otel.otel_metrics_") && sql.include?("$__timeInterval") }
    end
    # A rate, the readings of an up-down counter or a gauge, a percentile, and a share.
    forms = ["$__interval_s", "argMax(Value, TimeUnix)", "argMaxIf(Value, TimeUnix,", "max(Value)", "maxIf(Value,",
             "quantilesExactWeighted(", ") / sum(Count)"]
    found = forms.select { |form| panels.any? { |panel| queries.call(panel).any? { |sql| sql.include?(form) } } }

    assert_equal forms, found
    panels.each { |panel| assert_equal "30s", panel["interval"], panel["title"] }
  end

  # Grafana shows every entry for a filter that the dashboard it opens does not have, or that its queries
  # do not use, and cuts a link at a "#", as in OrdersController#index, that is not encoded. A link may
  # set no filter, such as to every log entry that the Overview counts.
  test "links panels to dashboards by filters that they have" do
    run_generator

    links = dashboards.flat_map { |dashboard| dashboard_links(dashboard).map { |url| [dashboard, url] } }

    assert_equal ["Database", "Jobs", "Logs", "Metrics", "Overview", "Rails", "Semantic Logger"],
                 links.map { |dashboard, _| dashboard["title"] }.uniq.sort
    links.each do |dashboard, url|
      path, query = url.split("?", 2)
      set         = query.scan(/(?:\A|&)var-(\w+)=/).flatten
      passed_on   = query.scan(/\$\{(\w+):queryparam\}/).flatten
      opened      = dashboards.find { |candidate| path == "/d/#{candidate['uid']}/#{slug(candidate)}" }

      refute_nil opened, url
      assert_includes query, "${__url_time_range}", url
      assert_empty (set + passed_on) - variables(opened), url
      assert_empty passed_on - variables(dashboard), url
      assert_empty (variables(dashboard) & %w[service process]) - set - passed_on, url
      assert_empty query.scan(/\$\{__(?:data|field)\.[^}]*\}/).grep_v(/:percentencode\}\z/), url
    end
  end

  test "applies every filter of the Logs dashboard to each of its panels" do
    run_generator

    logs = dashboards.find { |dashboard| dashboard["title"] == "Logs" }

    logs["panels"].each do |panel|
      sql = panel.dig("targets", 0, "rawSql")

      variables(logs).each { |name| assert_includes sql, "${#{name}:sqlstring}", panel["title"] }
      # Only one entry of a request names its action, so the others are found by its request id.
      assert_includes sql, "OR LogAttributes['request_id'] IN (", panel["title"]
      # Semantic Logger sends each key of the job_classes of perform_all_later as its own attribute.
      assert_includes sql, "OR mapContains(LogAttributes, concat('job_classes.', ${job:sqlstring}))", panel["title"]
      # Sidekiq tags every entry logged while a job runs with its class as `class`, that of the job that
      # Active Job wraps included, and its jid; an entry about another job has that job's job_class.
      assert_includes sql, "OR (LogAttributes['jid'] != '' AND LogAttributes['class'] = ${job:sqlstring}\n           " \
                           "AND LogAttributes['job_class'] IN ('', ${job:sqlstring}))", panel["title"]
      # Sidekiq tags its entries with the jid, which Active Job names its provider_job_id.
      assert_includes sql, "OR LogAttributes['jid'] = ${job_id:sqlstring}", panel["title"]
      assert_includes sql, "OR LogAttributes['provider_job_id'] = ${job_id:sqlstring}", panel["title"]
      # An entry without a trace links to its trace by a placeholder: an empty filter matches every entry.
      if panel["type"] == "logs"
        assert_includes sql, "if(TraceId = '', 'no trace', TraceId) AS trace_id", panel["title"]
      end
      # A failed query is often the cause of the exception that is logged.
      assert_includes sql, "OR position(LogAttributes['exception.stacktrace'], concat('Cause: ',", panel["title"]
      # The entry of an exception that rescue_from handled names it in its payload, as Rails does.
      assert_includes sql, "OR LogAttributes['exception_class'] = ${exception:sqlstring}", panel["title"]
    end
  end

  # The query builder fills in a new logs query only when the data source names the OpenTelemetry
  # schema of its table, and otherwise asks for the default logs configuration. The Collector writes
  # no traces, so the data source names no traces table.
  test "gives the data source the OpenTelemetry schema of its logs table, and no traces table" do
    run_generator

    datasource = YAML.load_file(destination_path("observability/grafana/provisioning/datasources/clickhouse.yaml"))
    json_data  = datasource.fetch("datasources").first.fetch("jsonData")

    assert json_data.dig("logs", "otelEnabled"), "logs.otelEnabled"
    assert_equal "latest", json_data.dig("logs", "otelVersion")
    refute json_data.key?("traces"), "the Collector writes no traces"
  end

  # The panel shows each displayed field as a column before the message, and its field selector lets a
  # viewer show any attribute, as LogAttributes is selected as the entries' labels.
  test "shows the logger and duration of each log entry as columns, and lets viewers choose more" do
    run_generator

    logs    = dashboards.find { |dashboard| dashboard["title"] == "Logs" }
    entries = logs["panels"].find { |panel| panel["type"] == "logs" }
    sql     = entries.dig("targets", 0, "rawSql")

    assert_equal %w[logger duration ___LOG_LINE_BODY___], entries.dig("options", "displayedFields")
    assert entries.dig("options", "showFieldSelector")
    assert_includes sql, "ScopeName AS logger"
    assert_includes sql, "LogAttributes['semantic_logger.duration_ms']"
    assert_includes sql, " AS duration,"
    assert_includes sql, "LogAttributes) AS labels"
    # Grafana shows a label before a field of the same name, so an attribute named like a column is
    # renamed, or a payload's own duration would replace the entry's.
    columns = sql[/\ASELECT (.*?)\nFROM /m, 1].scan(/ AS (\w+)/).flatten - ["labels"]
    renamed = sql[/if\(k IN \((.*?)\)/, 1].scan(/'(\w+)'/).flatten

    assert_equal columns.sort, renamed.sort
  end

  # One process can be in trouble while the others hide it, such as a Puma worker with a full pool.
  test "lets every dashboard show one process, in each of its panels" do
    run_generator

    dashboards.each do |dashboard|
      assert_includes variables(dashboard), "process", dashboard["title"]

      dashboard["panels"].each do |panel|
        next if panel["type"] == "row"

        panel["targets"].each do |target|
          sql = target["rawSql"]

          # Each query of a table filters it by the service, so each must filter it by the process too, by
          # the resource attribute that the process menu lists.
          assert_includes sql, PROCESS_FILTER, "#{dashboard['title']}: #{panel['title']}"
          assert_equal sql.scan("ServiceName = ${service:sqlstring}").size,
                       sql.scan(PROCESS_FILTER).size,
                       "#{dashboard['title']}: #{panel['title']}"
        end
      end
    end
  end

  # A change on any dashboard can be read against the same releases.
  test "marks each release on every dashboard, from the version that the application sets" do
    run_generator

    releases = dashboards.map do |dashboard|
      annotations = dashboard.dig("annotations", "list")

      assert_equal ["Releases"], annotations.map { |annotation| annotation["name"] }, dashboard["title"]
      annotations.first
    end

    assert_equal 1, releases.uniq.size, "every dashboard marks the releases in the same way"
    sql = releases.first.dig("target", "rawSql")

    assert_includes sql, "ResourceAttributes['service.version']"
    assert_includes sql, "ServiceName = ${service:sqlstring}"
    assert_includes sql, "$__timeFilter("
    # A process that started before the oldest data kept must not look like a release once it expires.
    assert_includes sql, "now() - INTERVAL 3 DAY"
  end

  # A process that the panels show, but that the menu does not list, cannot be chosen.
  test "lists in each process menu every process that its dashboard's panels show" do
    run_generator

    dashboards.each do |dashboard|
      menu   = dashboard.dig("templating", "list").find { |variable| variable["name"] == "process" }
      listed = metric_names(menu["query"])
      shown  = dashboard["panels"].flat_map { |panel| panel.fetch("targets", []) }.
               flat_map { |target| metric_names(target["rawSql"]) }.uniq

      (shown - listed).each do |metric|
        recorded_with = RECORDED_WITH[metric]

        assert recorded_with, "#{dashboard['title']}: add #{metric} to the process menu"
        assert_includes listed, recorded_with, "#{dashboard['title']}: #{metric}"
      end
    end
  end

  # Active Storage's operations run in any process, such as a job worker that only stores files, so its
  # metric is in the process menu, and its log entries are found by the logger that Active Storage logs to.
  test "shows Active Storage's operations on the Rails dashboard" do
    run_generator

    rails   = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    row     = rails["panels"].index { |panel| panel["type"] == "row" && panel["title"] == "Active Storage" }
    panels  = rails["panels"].drop(row + 1).take_while { |panel| panel["type"] != "row" }
    menu    = rails.dig("templating", "list").find { |variable| variable["name"] == "process" }
    metrics = panels.flat_map { |panel| panel["targets"] }.flat_map { |target| metric_names(target["rawSql"]) }
    links   = panels.flat_map { |panel| panel.dig("fieldConfig", "defaults").fetch("links", []) }.
              map { |link| link["url"] }.join("\n")
    titles  = panels.map { |panel| panel["title"] }

    assert_equal ["Active Storage operations by name", "Active Storage operation p95 by name",
                  "Active Storage errors by type", "Active Storage operations"], titles
    assert_equal ["rails.active_storage.operation.duration"], metrics.uniq
    assert_includes metric_names(menu["query"]), "rails.active_storage.operation.duration"
    assert_includes links, "&var-logger=ActiveStorage"
    assert_includes links, "&var-exception=${__field.labels.error:percentencode}"
  end

  # A request waits before any process records http.server.request.duration for it, and one whose
  # connection is hijacked has none, so the queue time is in the process menu.
  test "shows the request queue time on the Rails dashboard" do
    run_generator

    rails = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    panel = row_panels(rails, "Requests").find { |candidate| candidate["title"] == "Request queue time" }

    refute_nil panel
    assert_equal ["rack.request.queue.duration"], metric_names(panel.dig("targets", 0, "rawSql"))
    assert_includes metric_names(process_menu(rails)["query"]), "rack.request.queue.duration"
  end

  # Each event happens while the controller processes its action, so the process menu, which reads the
  # actions, lists every process that records one. Each links to the log entries that it is about.
  test "shows the controller events on the Rails dashboard" do
    run_generator

    rails  = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    panels = row_panels(rails, "Controller events")
    links  = panel_links(panels)

    assert_equal ["Rescued exceptions by type", "Halted callbacks by filter", "Redirects by action",
                  "Unsafe redirects by kind"], panels.pluck("title")
    assert_equal %w[rails.action_controller.rescued_exceptions rails.action_controller.halted_callbacks
                    rails.action_controller.redirects rails.action_controller.unsafe_redirects],
                 panel_metrics(panels)
    assert_includes links, "&var-exception=${__field.labels.error:percentencode}"
    assert_includes links, "&var-search=Filter%20chain%20halted"
    assert_includes links, "&var-action=${__field.labels.action:percentencode}"
    assert_includes links, "&var-search=redirect%20detected"
  end

  # A job worker builds and delivers mail that a request enqueued, so building mail is in the process
  # menu, and a mail is delivered by the process that builds it.
  test "shows mail on the Rails dashboard" do
    run_generator

    rails   = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    panels  = row_panels(rails, "Mail")
    metrics = panel_metrics(panels).uniq

    assert_equal ["Mail deliveries by mailer", "Mail delivery p95 by mailer", "Mail build p95 by action",
                  "Mail delivery errors by type"], panels.pluck("title")
    assert_equal %w[rails.action_mailer.delivery.duration rails.action_mailer.process.duration], metrics
    assert_includes metric_names(process_menu(rails)["query"]), "rails.action_mailer.process.duration"
    assert_includes panel_links(panels), "&var-exception=${__field.labels.error:percentencode}"
  end

  # Puma's plugin reports its thread pool from Puma's own process, which may record no request, such as a
  # cluster's master, so the process menu reads its threads.
  test "shows Puma's thread pool on the Rails dashboard" do
    run_generator

    rails  = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    panels = row_panels(rails, "Puma")

    assert_equal ["Puma threads", "Puma thread use by process", "Requests waiting for a Puma thread"],
                 panels.pluck("title")
    assert_equal %w[puma.thread_pool.thread.limit puma.thread_pool.thread.count puma.thread_pool.pending_requests],
                 panel_metrics(panels).uniq
    assert_includes metric_names(process_menu(rails)["query"]), "puma.thread_pool.thread.count"
    assert_includes panel_links(panels), "&var-process=${__field.labels.process:percentencode}"
  end

  # Every process that loaded Action Cable reports its connections, a job worker that broadcasts included,
  # so the process menu reads them. Each links to the log entries of Action Cable.
  test "shows Action Cable on the Rails dashboard" do
    run_generator

    rails  = dashboards.find { |dashboard| dashboard["title"] == "Rails" }
    panels = row_panels(rails, "Action Cable")

    assert_equal ["WebSocket connections", "Subscriptions by channel", "Action Cable worker pool"],
                 panels.pluck("title")
    assert_equal %w[rails.action_cable.connection.count rails.action_cable.subscriptions
                    rails.action_cable.worker_pool.pending_tasks rails.action_cable.worker_pool.thread.limit
                    rails.action_cable.worker_pool.thread.count],
                 panel_metrics(panels)
    assert_includes metric_names(process_menu(rails)["query"]), "rails.action_cable.connection.count"
    assert_includes panel_links(panels), "&var-logger=ActionCable"
    assert_includes panel_links(panels), "&var-search=${__field.labels.channel:percentencode}%20transmitted"
  end

  # A transaction runs in a process that loaded Active Record, which reports its connection pools.
  test "shows transactions on the Database dashboard" do
    run_generator

    database = dashboards.find { |dashboard| dashboard["title"] == "Database" }
    panels   = row_panels(database, "Transactions")

    assert_equal ["Transactions by outcome", "Transaction latency", "Transactions rolled back"], panels.pluck("title")
    assert_equal ["rails.active_record.transaction.duration"], panel_metrics(panels).uniq
    assert_includes panel_links(panels), "&var-search=TRANSACTION"
  end

  # A continuable job is interrupted, resumed and runs its steps while it performs, so the process menu,
  # which reads the jobs performed, lists every process that records them.
  test "shows Active Job's continuations on the Jobs dashboard" do
    run_generator

    jobs   = dashboards.find { |dashboard| dashboard["title"] == "Jobs" }
    panels = row_panels(jobs, "Continuations")

    assert_equal ["Step duration p95 by job and step", "Interrupts and resumes by job"],
                 panels.pluck("title")
    assert_equal %w[rails.active_job.step.duration rails.active_job.interrupts rails.active_job.resumes],
                 panel_metrics(panels)
    assert_equal ["&var-job=${__field.labels.job:percentencode}"], panel_links(panels).scan(/&var-[^\n]*$/).uniq
  end

  # Sidekiq's and Delayed Job's job loggers record messaging metrics too, under their own messaging system,
  # so each query of the Jobs dashboard, which is about Active Job, reads only Active Job's, as its process
  # menu does.
  test "reads only Active Job's messaging metrics on the Jobs dashboard" do
    run_generator

    jobs    = dashboards.find { |dashboard| dashboard["title"] == "Jobs" }
    queries = jobs["panels"].flat_map do |panel|
      panel.fetch("targets", []).map { |target| [panel["title"], target["rawSql"]] }
    end
    queries << ["process menu", process_menu(jobs)["query"]]
    messaging = queries.select { |_, sql| metric_names(sql).any? { |name| name.start_with?("messaging.") } }

    refute_empty messaging
    messaging.each { |title, sql| assert_includes sql, "Attributes['messaging.system.name'] = 'active_job'", title }
  end

  # A panel that names each series after its metric strips a prefix that every metric it reads has, so
  # that a renamed metric cannot leave the old prefix in its legend.
  test "strips only a prefix of the metrics that a panel reads from their names" do
    run_generator

    dashboard_panels.each do |panel|
      sql = panel.dig("targets", 0, "rawSql").to_s
      sql.scan(/replaceOne\(MetricName, '([^']*)'/).flatten.each do |prefix|
        metric_names(sql).each { |name| assert name.start_with?(prefix), "#{panel['title']}: #{name} has no #{prefix}" }
      end
    end
  end

  # When the time range changes, Grafana changes a value that its menu does not list, such as a process
  # from a link, to one that it does.
  test "covers the time until data expires in the service and process menus" do
    run_generator

    menus = dashboards.flat_map { |dashboard| dashboard.dig("templating", "list") }.
            select { |variable| variable["type"] == "query" }

    assert_file "observability/otel-collector.yaml", /ttl: 72h\b/
    assert_equal({"service" => 7, "process" => 7, "metric" => 1}, menus.map { |menu| menu["name"] }.tally)
    menus.each do |menu|
      assert_includes menu["query"], "now() - INTERVAL 3 DAY", menu["name"]
      # Grafana's variable editor shows the definition, and saves it as the query.
      assert_equal menu["query"], menu["definition"], menu["name"]
    end
  end

  test "lists every environment's appenders, then adds the OTLP ones to development" do
    run_generator

    assert_file "config/environments/development.rb" do |config|
      block = config[/  config\.rails_semantic_logger\.appenders do \|appenders\|\n.*?\n  end\n/m].to_s

      assert_includes block, "    appenders.add(file_name: "
      assert_includes block, "    appenders.add(appender: :otlp)\n    " \
                             "appenders.add(metric: :otlp, interval: 10)\n"
      refute_includes config, "#   bin/rails generate rails_semantic_logger:observability"
      application = "  end\n\n  # The service.name of the logs and metrics sent to the observability stack.\n  " \
                    "config.semantic_logger.application = \"dummy\"\n"

      assert_includes config, application
      refute_nil Ripper.sexp(config), "development.rb is not valid Ruby:\n#{config}"
    end
    assert_file "config/environments/production.rb" do |config|
      assert_includes config, "appenders.add(file_name: "
      refute_includes config, "\n    appenders.add(appender: :otlp)"
    end
  end

  test "adds the OTLP appenders inside the development appenders the application declared" do
    write("config/environments/development.rb", <<~RUBY)
      Rails.application.configure do
        config.rails_semantic_logger.appenders do |list|
          list.add(io: $stdout, formatter: :json)
        end
      end
    RUBY

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_match(/list\.add\(io: \$stdout, formatter: :json\)\n\n(?:    #.*\n)+/, config)
      assert_includes config, "    list.add(appender: :otlp)\n    " \
                              "list.add(metric: :otlp, interval: 10)\n  end\n"
      refute_includes config, "log/development.log"
      refute_nil Ripper.sexp(config), config
    end
  end

  test "adds a development block of only the OTLP appenders when config/application.rb declares the appenders" do
    write("config/application.rb", <<~RUBY)
      config.rails_semantic_logger.appenders do |appenders|
        appenders.add(io: $stdout, formatter: :json)
      end
    RUBY

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "    appenders.add(appender: :otlp)\n"
      refute_includes config, "log/development.log"
      refute_nil Ripper.sexp(config), config
    end
  end

  test "says where to add the OTLP appenders when it finds no appenders block, and changes nothing" do
    unusual = "config = Rails.application.config\nconfig.enable_reloading = true\n"
    write("config/environments/development.rb", unusual)

    output = run_generator

    assert_file "config/environments/development.rb", unusual
    assert_includes output, "development.rb: found no appenders block that always applies to add the OTLP " \
                            "appenders to. Add them in a config.rails_semantic_logger.appenders block that also " \
                            "lists the default appenders, since a block of only these turns off the default log " \
                            "file and screen output:"
    assert_includes output, "appenders.add(appender: :otlp)"
  end

  # Declarations add up, so a block of only the OTLP appenders adds to those of config/application.rb.
  test "says to add the OTLP appenders in a block of their own when development has no configure block" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.appenders { |appenders| appenders.add(io: $stdout) }
        end
      end
    RUBY
    unusual = "config = Rails.application.config\nconfig.enable_reloading = true\n"
    write("config/environments/development.rb", unusual)

    output = run_generator

    assert_file "config/environments/development.rb", unusual
    assert_includes output, "development.rb: found no `.configure do` block to add the OTLP appenders to. Add them " \
                            "in a config.rails_semantic_logger.appenders block:"
  end

  test "adds the OTLP appenders to a CRLF development file" do
    write("config/environments/development.rb", DEVELOPMENT.gsub("\n", "\r\n"))

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "    appenders.add(appender: :otlp)\r\n"
      refute_includes config, "\r\r"
      refute_match(/[^\r]\n/, config)
    end
  end

  test "adds a block of only the OTLP appenders when development declares its appenders with braces" do
    declared = "Rails.application.configure do\n  " \
               "config.rails_semantic_logger.appenders { |a| a.add(io: $stdout) }\nend\n"
    write("config/environments/development.rb", declared)

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "{ |a| a.add(io: $stdout) }"
      assert_includes config, "    appenders.add(appender: :otlp)\n"
      refute_nil Ripper.sexp(config), config
    end
  end

  test "adds a block of only the OTLP appenders to a CRLF file after MyApp::Application.configure" do
    declared = "Dummy::Application.configure do\n  " \
               "config.rails_semantic_logger.appenders { |a| a.add(io: $stdout) }\nend\n"
    write("config/environments/development.rb", declared.gsub("\n", "\r\n"))

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config,
                      "Dummy::Application.configure do\r\n  config.rails_semantic_logger.appenders do |appenders|\r\n"
      assert_includes config, "    appenders.add(appender: :otlp)\r\n"
      refute_match(/[^\r]\n/, config)
    end
  end

  test "adds only the OTLP log appender when development already sends its metrics to OTLP" do
    metrics = "Rails.application.configure do\n  " \
              "config.rails_semantic_logger.appenders { |a| a.add(metric: :otlp) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_equal 1, config.scan("metric: :otlp").size
    end
    # A metric appender declared in the appenders block sends the internal metrics by default.
    refute_includes output, "internal_metrics"
  end

  test "asks for the internal metrics when development's metric appender turns them off" do
    metrics = "Rails.application.configure do\n  " \
              "config.rails_semantic_logger.appenders { |a| a.add(metric: :otlp, internal_metrics: false) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "its `metric: :otlp` appender needs `internal_metrics: true`"
  end

  test "asks for the internal metrics when SemanticLogger.add_appender adds the metric appender" do
    metrics = "Rails.application.configure do\n  " \
              "SemanticLogger.add_appender(metric: :otlp)\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "its `metric: :otlp` appender needs `internal_metrics: true`"
  end

  # The install generator moves it into the appenders block, which gives it the internal metrics.
  test "says nothing of the internal metrics when config.semantic_logger.add_appender adds the metric appender" do
    metrics = "Rails.application.configure do\n  config.semantic_logger.add_appender(metric: :otlp)\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "config.semantic_logger.add_appender"
      assert_equal 1, config.scan("metric: :otlp").size
    end
    refute_includes output, "internal_metrics"
  end

  test "asks for the internal metrics when the metric appender reads them from elsewhere" do
    metrics = "Rails.application.configure do\n  config.rails_semantic_logger.appenders { |a| " \
              "a.add(metric: :otlp, internal_metrics: ENV.key?(\"SL_INTERNAL\")) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "its `metric: :otlp` appender needs `internal_metrics: true`"
  end

  test "asks for the internal metrics when only another metric appender sends them" do
    metrics = "Rails.application.configure do\n  config.rails_semantic_logger.appenders do |a|\n    " \
              "a.add(metric: :otlp, internal_metrics: false)\n    a.add(metric: :statsd)\n  end\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "its `metric: :otlp` appender needs `internal_metrics: true`"
  end

  test "asks for the internal metrics when calls without parentheses add the metric appenders" do
    metrics = "Rails.application.configure do\n  config.rails_semantic_logger.appenders do |a|\n    " \
              "a.add metric: :otlp, internal_metrics: false\n    a.add metric: :statsd\n  end\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "its `metric: :otlp` appender needs `internal_metrics: true`"
  end

  test "asks for the internal metrics in the warning of an OTLP metric appender that sends only sometimes" do
    metrics = "Rails.application.configure do\n  " \
              "config.rails_semantic_logger.appenders { |a| a.add_server(metric: :otlp) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    assert_includes output, "to OTLP only sometimes"
    assert_equal 1, output.scan("one in the appenders block does unless it says `internal_metrics: false`").size
  end

  test "says nothing of the internal metrics when development's metric appender sends them" do
    metrics = "Rails.application.configure do\n  config.rails_semantic_logger.appenders { |a| " \
              "a.add(metric: :otlp, url: ENV.fetch(\"OTLP_URL\", \"http://localhost:4318\"), " \
              "internal_metrics: true) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    refute_includes output, "internal_metrics"
  end

  test "adds no OTLP appender of a kind that development sends only sometimes, and says so" do
    sometimes = <<~RUBY
      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(file_name: "log/development.log")
          appenders.add(appender: :otlp) if ENV["OTLP"]
          appenders.add_server(metric: :otlp)
        end
      end
    RUBY
    write("config/environments/development.rb", sometimes)

    output = run_generator

    assert_includes output, "development.rb may send development's logs and metrics to OTLP only sometimes"
    assert_file "config/environments/development.rb", sometimes
  end

  test "counts a one-line block's add_server or conditional OTLP appender as sending only sometimes" do
    one_line = "Rails.application.configure do\n  " \
               "config.rails_semantic_logger.appenders { |a| a.add_server(metric: :otlp) }\nend\n"
    write("config/environments/development.rb", one_line)

    output = run_generator

    assert_includes output, "development.rb may send development's metrics to OTLP only sometimes"
    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_equal 1, config.scan("metric: :otlp").size
      assert_includes config, "# Send the logs to the local observability stack"
    end
  end

  test "counts an add_server OTLP appender after an add in a one-line block as sending only sometimes" do
    one_line = "Rails.application.configure do\n  " \
               "config.rails_semantic_logger.appenders { |a| a.add(io: $stdout); a.add_server(metric: :otlp) }\nend\n"
    write("config/environments/development.rb", one_line)

    output = run_generator

    assert_includes output, "development.rb may send development's metrics to OTLP only sometimes"
  end

  test "counts each add of a one-line block, a semicolon in a string not ending one" do
    metrics = "Rails.application.configure do\n  " \
              "config.rails_semantic_logger.appenders " \
              "{ |a| a.add(file_name: \"log/a;b.log\"); a.add(metric: :otlp) }\nend\n"
    write("config/environments/development.rb", metrics)

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_equal 1, config.scan("metric: :otlp").size
    end
  end

  test "does not end a statement at a semicolon inside a nested block or an interpolation" do
    [
      "{ |a| a.add(formatter: :json); [1].each { |x| x; x }; a.add_server(metric: :otlp) }",
      "{ |a| a.add(file_name: \"log/\#{ENV['X']; 'a'}.log\"); a.add_server(metric: :otlp) }"
    ].each do |block|
      write("config/environments/development.rb",
            "Rails.application.configure do\n  config.rails_semantic_logger.appenders #{block}\nend\n")

      assert_includes run_generator, "development.rb may send development's metrics to OTLP only sometimes", block
    end
  end

  test "counts an add_server after an add on one line of an appenders block as sending only sometimes" do
    several = <<~RUBY
      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(io: $stdout); appenders.add_server(metric: :otlp)
        end
      end
    RUBY
    write("config/environments/development.rb", several)

    assert_includes run_generator, "development.rb may send development's metrics to OTLP only sometimes"
  end

  test "adds nothing to an appenders block with a condition on its end, and a comment inside" do
    conditional = <<~RUBY
      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(io: $stdout, formatter: :json) # for the log service
          appenders.add(file_name: "log/development.log")
        end if ENV["JSON"]
      end
    RUBY
    write("config/environments/development.rb", conditional)

    run_generator

    assert_file "config/environments/development.rb", conditional
  end

  test "adds no OTLP appenders a second time, beside a conditional line of the block" do
    run_generator
    conditional = "    appenders.add(io: $stdout) if ENV[\"STDOUT\"]\n"
    first       = File.read(destination_path("config/environments/development.rb")).
                  sub("    appenders.add_server(", "#{conditional}    appenders.add_server(")
    write("config/environments/development.rb", first)

    run_generator

    assert_file "config/environments/development.rb", first
  end

  test "keeps development's settings when destroyed" do
    declared = "Rails.application.configure do\n  " \
               "config.rails_semantic_logger.appenders { |a| a.add(io: $stdout) }\nend\n"
    write("config/environments/development.rb", declared)

    run_generator [], behavior: :revoke

    assert_file "config/environments/development.rb", declared
  end

  test "leaves development alone when it already sends to OTLP" do
    run_generator
    configured = File.read(destination_path("config/environments/development.rb"))

    run_generator

    assert_file "config/environments/development.rb", configured
  end

  test "changes no file with --pretend, nor lets the install generator change one" do
    run_generator %w[--pretend]

    assert_file "config/environments/development.rb", DEVELOPMENT
    assert_file "config/environments/production.rb", DEVELOPMENT
    assert_no_file "compose.observability.yml"
  end

  test "drops the hint to run it from the block that rails_semantic_logger:install wrote before" do
    Rails::Generators.invoke("rails_semantic_logger:install", [], destination_root: destination_root, behavior: :invoke,
                                                                  quiet: true)

    assert_file "config/environments/development.rb", %r{bin/rails generate rails_semantic_logger:observability}

    run_generator

    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "#   bin/rails generate rails_semantic_logger:observability"
      assert_includes config, "    appenders.add(appender: :otlp)\n"
      refute_nil Ripper.sexp(config)
    end
  end

  test "drops only the hint to run it when development already sends to OTLP, unless pretending" do
    Rails::Generators.invoke("rails_semantic_logger:install", [], destination_root: destination_root, behavior: :invoke,
                                                                  quiet: true)
    hint       = %r{\n *# To also send the logs and metrics to a local.*\n *#   bin/rails generate .*:observability\n}
    configured = File.read(destination_path("config/environments/development.rb")).sub(
      "    appenders.add_server",
      "    appenders.add(appender: :otlp)\n    appenders.add(metric: :otlp)\n    appenders.add_server"
    )
    write("config/environments/development.rb", configured)

    assert_match hint, configured

    assert_match(/update .*development.rb: remove the hint/, run_generator(%w[--pretend]))
    assert_file "config/environments/development.rb", configured

    output = run_generator

    assert_match(/update .*development.rb: remove the hint/, output)
    assert_match(/already sends its logs and metrics to OTLP/, output)
    assert_file "config/environments/development.rb", configured.sub(hint, "")

    refute_match(/remove the hint/, run_generator)
  end

  test "adds nothing to an appenders block inside a condition, and does not say the logs go to the stack" do
    conditional = <<~RUBY
      Rails.application.configure do
        config.enable_reloading = true
        if ENV["JSON"]
          config.rails_semantic_logger.appenders do |appenders|
            appenders.add(io: $stdout, formatter: :json)
          end
        end
      end
    RUBY
    write("config/environments/development.rb", conditional)

    output = run_generator

    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
    end
    assert_includes output, "Development does not send to the stack yet"
    refute_includes output, "now goes to the stack"
  end

  test "adds no OTLP appenders when config/application.rb already sends to OTLP" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.appenders do |appenders|
            appenders.add(appender: :otlp)
            appenders.add(metric: :otlp)
          end
        end
      end
    RUBY

    run_generator

    assert_file "config/environments/development.rb", DEVELOPMENT
  end

  test "adds no OTLP appender of a kind that config/application.rb adds outside its application class" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)
      SemanticLogger.add_appender(appender: :otlp)

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
        end
      end
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "adds no OTLP appender that config/application.rb may add outside its application class, and says so" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)
      SemanticLogger.add_appender(appender: :otlp) if ENV["OTLP"]

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
        end
      end
    RUBY

    output = run_generator

    assert_includes output, "config/application.rb may send development's logs to OTLP only sometimes"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "adds the OTLP appenders when config/application.rb sends to OTLP outside its class only in production" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)
      if Rails.env.production?
        SemanticLogger.add_appender(appender: :otlp)
      end

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
          config.semantic_logger.add_appender(metric: :otlp) if Rails.env.production?
        end
      end
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "leaves development alone when a second configure block of its file already sends to OTLP" do
    development = <<~RUBY
      Rails.application.configure do
        config.enable_reloading = true
      end

      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(file_name: "log/development.log")
          appenders.add(appender: :otlp)
          appenders.add(metric: :otlp, internal_metrics: true)
        end
      end
    RUBY
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "already sends its logs and metrics to OTLP"
    refute_includes output, "only sometimes"
    refute_includes output, "to the stack yet"
    assert_file "config/environments/development.rb", development
  end

  test "adds no OTLP appender that a configure block after the application class of config/application.rb adds" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
        end
      end

      Rails.application.configure do
        SemanticLogger.add_appender(appender: :otlp)
      end
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "adds the OTLP appenders when a configure block after the application class sends to OTLP only in production" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
        end
      end

      Rails.application.configure do
        SemanticLogger.add_appender(appender: :otlp)
      end if Rails.env.production?
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "adds no OTLP appender that a configure block of development with a condition adds, and says so" do
    development = <<~RUBY
      Rails.application.configure do
        config.enable_reloading = true
      end

      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(file_name: "log/development.log") # the log file
          appenders.add(appender: :otlp)
          appenders.add(metric: :otlp, internal_metrics: true)
        end
      end if ENV["OTLP"]
    RUBY
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "development.rb may send development's logs and metrics to OTLP only sometimes"
    refute_includes output, "already sends"
    assert_file "config/environments/development.rb", development
  end

  test "adds no OTLP appender that development adds inside a condition around its settings, and says so" do
    development = <<~RUBY
      if ENV["OTLP"]
        Rails.application.configure do
          config.rails_semantic_logger.appenders do |appenders|
            appenders.add(file_name: "log/development.log")
            appenders.add(appender: :otlp)
            appenders.add(metric: :otlp, internal_metrics: true)
          end
        end
      end
    RUBY
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "development.rb may send development's logs and metrics to OTLP only sometimes"
    refute_includes output, "already sends"
    assert_file "config/environments/development.rb", development
  end

  test "adds no OTLP appender that development adds in a module with a condition of its own, and says so" do
    development = <<~RUBY
      module DevelopmentSettings
        Rails.application.configure do
          config.rails_semantic_logger.appenders do |appenders|
            appenders.add(file_name: "log/development.log") # the log file
            appenders.add(appender: :otlp)
            appenders.add(metric: :otlp, internal_metrics: true)
          end
        end
      end if ENV["OTLP"]
    RUBY
    write("config/environments/development.rb", development)

    output = run_generator

    assert_includes output, "development.rb may send development's logs and metrics to OTLP only sometimes"
    refute_includes output, "already sends"
    assert_file "config/environments/development.rb", development
  end

  test "adds no OTLP appender that config/application.rb adds in a module with a condition of its own, and says so" do
    write("config/application.rb", <<~RUBY)
      require_relative "boot"
      require "rails/all"
      Bundler.require(*Rails.groups)

      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1 # the version that the application was made with
          SemanticLogger.add_appender(appender: :otlp)
        end
      end if ENV["OTLP"]
    RUBY

    output = run_generator

    assert_includes output, "config/application.rb may send development's logs to OTLP only sometimes"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
  end

  test "keeps the application name that config/application.rb sets" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.semantic_logger.application = "storefront"
        end
      end
    RUBY

    run_generator

    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "config.semantic_logger.application ="
      assert_includes config, "appenders.add(appender: :otlp)"
    end
  end

  test "does not take OTLP appenders that config/application.rb adds under a condition as sending" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          if Rails.env.production?
            config.rails_semantic_logger.appenders do |appenders|
              appenders.add(appender: :otlp)
            end
          end
        end
      end
    RUBY

    output = run_generator

    refute_includes output, "already sends its logs and metrics to OTLP"
    refute_includes output, "now goes to the stack"
  end

  test "adds both OTLP appenders to development when config/application.rb sends to OTLP only in production" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.load_defaults 8.1
          if Rails.env.production?
            config.semantic_logger.add_appender(appender: :otlp)
          end
          config.semantic_logger.add_appender(metric: :otlp) if Rails.env.production?
        end
      end
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      assert_includes config, "appenders.add(appender: :otlp)\n"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
    assert_includes output, "now goes to the stack as well"
  end

  {
    "if ENV"                => "config.semantic_logger.add_appender(appender: :otlp) if ENV[\"OTLP\"]",
    "unless production"     => "unless Rails.env.production?\n  " \
                               "config.semantic_logger.add_appender(appender: :otlp)\nend",
    "if development"        => "config.semantic_logger.add_appender(appender: :otlp) if Rails.env.development?",
    "if local"              => "if Rails.env.local?\n  config.semantic_logger.add_appender(appender: :otlp)\nend",
    "condition &&"          => "ENV[\"OTLP\"] && config.semantic_logger.add_appender(appender: :otlp)",
    "else of if production" => "if Rails.env.production?\n  " \
                               "config.semantic_logger.add_appender(appender: :otlp, url: \"https://otlp\")\n" \
                               "else\n  config.semantic_logger.add_appender(appender: :otlp)\nend",
    "case"                  => "case Rails.env\nwhen \"development\" then " \
                               "config.semantic_logger.add_appender(appender: :otlp)\nend",
    "production or ENV"     => "if Rails.env.production? || ENV[\"OTLP\"]\n  " \
                               "config.semantic_logger.add_appender(appender: :otlp)\nend"
  }.each do |name, condition|
    test "adds no OTLP appender that config/application.rb may add in development: #{name}" do
      write("config/application.rb", <<~RUBY)
        module Shop
          class Application < Rails::Application
        #{condition.gsub(/^/, '    ')}
          end
        end
      RUBY

      output = run_generator

      assert_includes output, "config/application.rb may send development's logs to OTLP only sometimes"
      assert_file "config/environments/development.rb" do |config|
        refute_includes config, "appender: :otlp"
        assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
      end
    end
  end

  {
    "== staging"      => "config.semantic_logger.add_appender(appender: :otlp) if Rails.env == \"staging\"",
    "unless local"    => "unless ::Rails.env.local?\n  config.semantic_logger.add_appender(appender: :otlp)\nend",
    "production &&"   => "Rails.env.production? && config.semantic_logger.add_appender(appender: :otlp)",
    "not development" => "if !Rails.env.development? && ENV[\"OTLP\"]\n  " \
                         "config.semantic_logger.add_appender(appender: :otlp)\nend",
    "development or"  => "Rails.env.development? || config.semantic_logger.add_appender(appender: :otlp)",
    "!= development"  => "config.semantic_logger.add_appender(appender: :otlp) if \"development\" != Rails.env"
  }.each do |name, condition|
    test "adds the OTLP appenders when config/application.rb sends to OTLP only in other environments: #{name}" do
      write("config/application.rb", <<~RUBY)
        module Shop
          class Application < Rails::Application
        #{condition.gsub(/^/, '    ')}
          end
        end
      RUBY

      output = run_generator

      refute_includes output, "only sometimes"
      assert_file "config/environments/development.rb", /^    appenders\.add\(appender: :otlp\)$/
    end
  end

  test "takes an OTLP appender that config/application.rb adds after initializing as always sending" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.after_initialize do
            SemanticLogger.add_appender(appender: :otlp)
          end
        end
      end
    RUBY

    output = run_generator

    refute_includes output, "only sometimes"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
    assert_includes output, "now goes to the stack as well"
  end

  test "names config/application.rb when its appender that sends only sometimes applies to development" do
    write("config/application.rb", <<~RUBY)
      module Shop
        class Application < Rails::Application
          config.rails_semantic_logger.appenders do |appenders|
            appenders.add(io: $stdout)
            appenders.add_server(appender: :otlp)
          end
        end
      end
    RUBY

    output = run_generator

    assert_includes output, "config/application.rb may send development's logs to OTLP only sometimes"
    refute_includes output, "development.rb may send development's"
    assert_file "config/environments/development.rb" do |config|
      refute_includes config, "appender: :otlp"
      assert_includes config, "appenders.add(metric: :otlp, interval: 10)\n"
    end
    assert_includes output, "Development may not always send to the stack yet: make it always send its logs to OTLP"
    refute_includes output, "now goes to the stack"
  end

  test "says neither that development already sends to OTLP nor that it goes to the stack when it does so sometimes" do
    sometimes = <<~RUBY
      Rails.application.configure do
        config.rails_semantic_logger.appenders do |appenders|
          appenders.add(file_name: "log/development.log")
          appenders.add(appender: :otlp) if ENV["OTLP"]
          appenders.add(metric: :otlp) if ENV["OTLP"]
        end
      end
    RUBY
    write("config/environments/development.rb", sometimes)

    output = run_generator

    assert_includes output, "development.rb may send development's logs and metrics to OTLP only sometimes"
    refute_includes output, "already sends its logs and metrics to OTLP"
    refute_includes output, "now goes to the stack"
    assert_includes output, "Development may not always send to the stack yet: make it always send its logs and metrics"
    assert_file "config/environments/development.rb", sometimes
  end

  test "prints no next steps when destroyed" do
    run_generator
    output = run_generator [], behavior: :revoke

    refute_includes output, "Development does not send"
    refute_includes output, "now goes to the stack"
  end

  test "says, when pretending, that the OTLP appenders go in the block that the install step writes" do
    output = run_generator %w[--pretend]

    refute_includes output, "found no appenders block"
    assert_includes output, "rails_semantic_logger:install writes"
  end

  test "keeps the application name that development already sets" do
    write("config/environments/development.rb",
          DEVELOPMENT.sub("config.enable_reloading = true", "config.enable_reloading = true\n  " \
                                                            'config.semantic_logger.application = "storefront"'))

    run_generator

    assert_file "config/environments/development.rb" do |config|
      assert_includes config, 'config.semantic_logger.application = "storefront"'
      assert_equal 1, config.scan("config.semantic_logger.application =").size
    end
  end

  private

  def write(path, content)
    full = destination_path(path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  # Returns [Array<Hash>] every dashboard that the generator wrote.
  def dashboards
    Dir[destination_path("observability/grafana/dashboards/*.json")].map { |path| JSON.parse(File.read(path)) }
  end

  # Returns [Array<Hash>] the panels, and rows, of every dashboard that the generator wrote.
  def dashboard_panels = dashboards.flat_map { |dashboard| dashboard.fetch("panels") }

  def variables(dashboard) = dashboard.dig("templating", "list").map { |variable| variable["name"] }

  # Returns [String] the part of a dashboard's URL that Grafana makes of its title.
  def slug(dashboard) = dashboard["title"].downcase.gsub(/[^a-z0-9]+/, "-")

  # Returns [Array<String>] the names of the metrics that the SQL reads, by MetricName = or IN.
  def metric_names(sql)
    sql.scan(/MetricName\s*(?:=\s*'([^']+)'|IN\s*\(([^)]*)\))/).flat_map do |one, list|
      one ? [one] : list.scan(/'([^']+)'/).flatten
    end.uniq
  end

  # Returns [Array<String>] the URL of each link of the dashboard's series and columns.
  def dashboard_links(dashboard)
    configs    = dashboard.fetch("panels").filter_map { |panel| panel["fieldConfig"] }
    properties = configs.flat_map { |config| config["overrides"] }.flat_map { |override| override["properties"] }
    links      = properties.select { |property| property["id"] == "links" }.flat_map { |property| property["value"] }
    links.concat(configs.flat_map { |config| config["defaults"].fetch("links", []) }).map { |link| link["url"] }
  end

  # Returns [Array<Hash>] the panels of the dashboard's row of that title, up to its next row.
  def row_panels(dashboard, title)
    row = dashboard["panels"].index { |panel| panel["type"] == "row" && panel["title"] == title }
    dashboard["panels"].drop(row + 1).take_while { |panel| panel["type"] != "row" }
  end

  def process_menu(dashboard)
    dashboard.dig("templating", "list").find { |variable| variable["name"] == "process" }
  end

  # Returns [String] the URLs of the panels' own links, one per line.
  def panel_links(panels)
    links = panels.flat_map { |panel| panel.dig("fieldConfig", "defaults").fetch("links", []) }
    links.map { |link| link["url"] }.join("\n")
  end

  # Returns [Array<String>] the metrics that the panels' queries read, in order.
  def panel_metrics(panels)
    panels.flat_map { |panel| metric_names(panel.dig("targets", 0, "rawSql")) }
  end

  def destination_path(path) = File.join(destination_root, path)
end
