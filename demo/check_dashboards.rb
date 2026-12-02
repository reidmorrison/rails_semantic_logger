# Runs the query of every panel of the generated Grafana dashboards through Grafana's query API, and
# fails when any of them returns an error or no rows. It proves that the dashboards, the data source,
# the Collector and ClickHouse fit together, against the data that the demo traffic produced.
#
# It also follows each panel's links to the Logs dashboard, with the values of the panel's own rows, and
# fails when no row's link finds any log entries.
#
# It runs each dashboard's annotations too, such as the releases, and fails when one marks nothing, so
# the demo must have started a second version of the app first.
#
# On a dashboard with a process menu, it runs the menu's own query, and fails when it lists no process, or
# when a panel returns no rows for any process that it lists, so that the menu's processes are those that
# the panels filter on. It does not check that the menu lists every process that a panel shows.
#
# Usage:
#   ruby check_dashboards.rb <dashboards directory> <service name>
#
# Environment:
#   GRAFANA_URL: default http://localhost:3001
#   SINCE:       how far back to query, in minutes; default 30
#   SKIP:        comma-separated panel titles that may return no rows, such as "Retries and discards"
require "json"
require "net/http"
require "uri"
require_relative "dashboard_link"

class DashboardCheck
  # The text that each dashboard variable takes while checking. A filter of the log entries left empty
  # matches every entry, and the process "all" matches every process.
  def initialize(dashboards_dir:, service:, grafana_url:, since_minutes:, skip:)
    @dashboards_dir = dashboards_dir
    @variables      = {
      "service" => service, "process" => "all", "search" => "", "request_id" => "", "action" => "", "job" => "",
      "exception" => ""
    }
    @grafana        = URI(grafana_url)
    @since_ms       = since_minutes * 60_000
    @skip           = skip
  end

  # Returns [Array<String>] a line for each panel or link that failed, empty when every panel returned
  # rows, and every link found log entries.
  def failures
    @processes = {}.compare_by_identity
    dashboards.each do |dashboard|
      processes = menu_processes(dashboard)
      panels(dashboard).each { |panel| @processes[panel] = processes }
    end

    annotation_failures + dashboards.flat_map do |dashboard|
      panels(dashboard).reject { |panel| @skip.include?(panel["title"]) }.flat_map do |panel|
        panel_failures("#{dashboard['title']} / #{panel['title']}", panel)
      end
    end
  end

  private

  def dashboards
    @dashboards ||= Dir[File.join(@dashboards_dir, "*.json")].map { |path| JSON.parse(File.read(path)) }
  end

  def panels(dashboard) = dashboard["panels"].reject { |panel| panel["type"] == "row" }

  def annotation_failures
    dashboards.flat_map do |dashboard|
      dashboard.dig("annotations", "list").to_a.filter_map do |annotation|
        # Grafana's own annotations have no query.
        next unless annotation["target"]

        title = "#{dashboard['title']} / #{annotation['name']} (annotation)"
        # Grafana gives the query its annotation's data source.
        target = annotation["target"].merge("datasource" => annotation["datasource"])
        count  = row_count(target_frames(target, @variables))
        next "#{title}: marks nothing" if count.zero?

        puts "ok   #{title} (#{count} marked)"
        nil
      rescue StandardError => e
        "#{title}: #{e.message}"
      end
    end
  end

  def panel_failures(title, panel)
    frames = frames_of(panel, @variables)
    count  = row_count(frames)
    return ["#{title}: no rows"] if count.zero?

    puts "ok   #{title} (#{count} rows)"
    rows = link_values(frames)
    [process_failure(title, panel)].compact +
      DashboardLink.of(panel).filter_map { |link| link_failure("#{title} / #{link.title}", link, rows) }
  rescue StandardError => e
    ["#{title}: #{e.message}"]
  end

  # One process with rows is enough, as each panel may show what only some processes do, such as jobs.
  def process_failure(title, panel)
    processes = @processes.fetch(panel)
    return if processes.nil?
    return "#{title}: its process menu failed: #{processes.message}" if processes.is_a?(StandardError)
    return "#{title}: the process menu lists no process" if processes.empty?

    found = processes.find { |id| row_count(frames_of(panel, @variables.merge("process" => id))).positive? }
    return "#{title}: no rows for any process of its menu" unless found

    puts "ok   #{title} (process #{found[0, 8]})"
    nil
  rescue StandardError => e
    "#{title}: for a process of its menu: #{e.message}"
  end

  # Returns [Array<String>] the ids of the processes that the dashboard's process menu lists, nil when it
  # has no process menu, or the error that its query raised, which each of its panels then reports.
  def menu_processes(dashboard)
    menu = dashboard.dig("templating", "list").find { |variable| variable["name"] == "process" }
    return unless menu

    target = {"refId" => "A", "datasource" => menu["datasource"], "editorType" => "sql", "format" => 1,
              "rawSql" => menu["query"]}
    target_frames(target, @variables).flat_map { |frame| frame.dig("data", "values")&.first.to_a } - ["all"]
  rescue StandardError => e
    e
  end

  # Some rows may have no log entries to find, such as a query without a summary, so one row is enough.
  def link_failure(title, link, rows)
    entries = log_entries_panel(link.dashboard_uid)
    usable  = rows.select { |row| link.for?(row) }
    return "#{title}: no row has every value that the link uses" if usable.empty?

    found = usable.count do |row|
      row_count(frames_of(entries, @variables.merge(link.variables(@variables, row)))).positive?
    end
    return "#{title}: no log entries" if found.zero?

    puts "ok   #{title} (found by #{found} of #{usable.size})"
    nil
  rescue StandardError => e
    "#{title}: #{e.message}"
  end

  def log_entries_panel(uid)
    dashboard = dashboards.find { |candidate| candidate["uid"] == uid } || raise("no dashboard #{uid}")
    panels(dashboard).find { |panel| panel["type"] == "logs" } || raise("no log entries panel in #{uid}")
  end

  def row_count(frames) = frames.sum { |frame| frame.dig("data", "values")&.first&.size.to_i }

  # Returns [Array<Hash>] the values that a link can use: the labels of each series, or else the columns
  # of each row.
  def link_values(frames)
    frames.flat_map do |frame|
      fields = frame.dig("schema", "fields")
      labels = fields.filter_map { |field| field["labels"] }
      next labels if labels.any?

      frame.dig("data", "values").transpose.map { |row| fields.map { |field| field["name"] }.zip(row).to_h }
    end.uniq
  end

  def frames_of(panel, variables)
    panel["targets"].flat_map { |target| target_frames(target, variables) }
  end

  def target_frames(target, variables)
    now      = (Time.now.to_f * 1000).to_i
    query    = target.merge(
      "rawSql" => interpolate(target["rawSql"], variables), "intervalMs" => 10_000, "maxDataPoints" => 500
    )
    body     = {"queries" => [query], "from" => (now - @since_ms).to_s, "to" => now.to_s}
    response = post("/api/ds/query", body)
    results  = JSON.parse(response.body).fetch("results")
    results.values.flat_map do |result|
      raise result["error"] if result["error"]

      result.fetch("frames", [])
    end
  end

  # Grafana's front end fills in the dashboard variables; the query API does not, so it is done here,
  # as the `:sqlstring` format does: quoted, with each quote doubled.
  def interpolate(sql, variables)
    sql.gsub(/\$\{(\w+)(?::sqlstring)?\}/) do
      value = variables.fetch(Regexp.last_match(1))
      sql_string?(Regexp.last_match(0)) ? "'#{value.gsub("'", "''")}'" : value
    end
  end

  def sql_string?(reference) = reference.end_with?(":sqlstring}")

  def post(path, body)
    request = Net::HTTP::Post.new(path, "Content-Type" => "application/json")
    request.body = JSON.generate(body)
    response = Net::HTTP.start(@grafana.host, @grafana.port) { |http| http.request(request) }
    raise "HTTP #{response.code}: #{response.body[0, 300]}" unless response.is_a?(Net::HTTPSuccess)

    response
  end
end

if $PROGRAM_NAME == __FILE__
  dashboards_dir, service = ARGV
  abort("Usage: ruby #{File.basename(__FILE__)} <dashboards directory> <service name>") unless dashboards_dir && service

  check = DashboardCheck.new(
    dashboards_dir: dashboards_dir,
    service:        service,
    grafana_url:    ENV.fetch("GRAFANA_URL", "http://localhost:3001"),
    since_minutes:  Integer(ENV.fetch("SINCE", "30")),
    skip:           ENV.fetch("SKIP", "").split(",").map(&:strip)
  )
  failures = check.failures
  failures.each { |failure| warn("FAIL #{failure}") }
  exit(failures.empty? ? 0 : 1)
end
