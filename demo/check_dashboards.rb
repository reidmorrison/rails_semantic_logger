# Runs the query of every panel of the generated Grafana dashboards through Grafana's query API, and
# fails when any of them returns an error or no rows. It proves that the dashboards, the data source,
# the Collector and ClickHouse fit together, against the data that the demo traffic produced.
#
# Each dashboard's variables take the values that it opens with: the service given, every process, and
# each filter as it starts, such as empty. A panel that reads a variable chosen from a menu of the
# dashboard, such as the metric of the Metrics dashboard, is tried with each value that the menu lists,
# until one gives it rows.
#
# It also follows each panel's links, with the values of the panel's own rows: a link to a dashboard of
# log entries fails when no row's link finds any; a link to another dashboard, when there is none of
# its uid.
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
#   GRAFANA_URL: default http://localhost:3301
#   SINCE:       how far back to query, in minutes; default 30
#   SKIP:        comma-separated panel titles that may return no rows, such as "Retries and discards"
require "json"
require "net/http"
require "uri"
require_relative "dashboard_link"

class DashboardCheck
  # The variables whose values the check sets itself, rather than taking them from a menu.
  OWN = %w[service process].freeze

  # The most rows of a panel that a link is tried with, until one finds something: each row costs a
  # query, and some rows have nothing to find, such as an entry without a trace.
  LINK_ROWS = 100

  def initialize(dashboards_dir:, service:, grafana_url:, since_minutes:, skip:)
    @dashboards_dir = dashboards_dir
    @service        = service
    @grafana        = URI(grafana_url)
    @since_ms       = since_minutes * 60_000
    @skip           = skip
    @starts         = {}.compare_by_identity
    @processes      = {}.compare_by_identity
  end

  # Returns [Array<String>] a line for each panel, link or annotation that failed, empty when every
  # panel returned rows, every link found what it opens, and every annotation marked something.
  def failures
    annotation_failures + dashboards.flat_map do |dashboard|
      panels(dashboard).reject { |panel| @skip.include?(panel["title"]) }.flat_map do |panel|
        panel_failures(dashboard, panel)
      end
    end
  end

  private

  def dashboards
    @dashboards ||= Dir[File.join(@dashboards_dir, "*.json")].map { |path| JSON.parse(File.read(path)) }
  end

  def panels(dashboard) = dashboard["panels"].reject { |panel| panel["type"] == "row" }

  def menus(dashboard) = dashboard.dig("templating", "list").to_a

  # Returns [Hash] the value of each variable of the dashboard when it opens: the service given, every
  # process, the value that each other variable starts with, and for a menu that lists its values from
  # a query, its first value.
  def start(dashboard)
    @starts[dashboard] ||= menus(dashboard).each_with_object({}) do |menu, values|
      values[menu["name"]] =
        case menu["name"]
        when "service" then @service
        when "process" then "all"
        else menu["type"] == "query" ? listed(menu, values).first.to_s : menu.dig("current", "value").to_s
        end
    end
  end

  # Returns [Array<String>] the values that the menu lists, given the variables before it.
  def listed(menu, values)
    target = {"refId" => "A", "datasource" => menu["datasource"], "editorType" => "sql", "format" => 1,
              "rawSql" => menu["query"]}
    target_frames(target, values).flat_map { |frame| frame.dig("data", "values")&.first.to_a }
  end

  # Returns [Array<Hash>] the variables to try the panel with, in turn: one set for each value of each
  # menu of the dashboard that lists its values from a query, other than the service and the process,
  # that the panel reads. Raises when such a menu lists nothing, as the panel then cannot be tried.
  def tries(dashboard, panel)
    sql     = panel["targets"].map { |target| target["rawSql"] }.join("\n")
    chosen  = menus(dashboard).select do |menu|
      menu["type"] == "query" && !OWN.include?(menu["name"]) && reads?(sql, menu["name"])
    end
    choices = chosen.map do |menu|
      values = listed(menu, start(dashboard))
      raise "its #{menu['name']} menu lists nothing" if values.empty?

      values.map { |value| [menu["name"], value] }
    end
    return [start(dashboard)] if choices.empty?

    choices.first.product(*choices.drop(1)).map { |pairs| start(dashboard).merge(pairs.to_h) }
  end

  def annotation_failures
    dashboards.flat_map do |dashboard|
      dashboard.dig("annotations", "list").to_a.filter_map do |annotation|
        # Grafana's own annotations have no query.
        next unless annotation["target"]

        title = "#{dashboard['title']} / #{annotation['name']} (annotation)"
        # Grafana gives the query its annotation's data source.
        target = annotation["target"].merge("datasource" => annotation["datasource"])
        count  = row_count(target_frames(target, start(dashboard)))
        next "#{title}: marks nothing" if count.zero?

        puts "ok   #{title} (#{count} marked)"
        nil
      rescue StandardError => e
        "#{title}: #{e.message}"
      end
    end
  end

  def panel_failures(dashboard, panel)
    title             = "#{dashboard['title']} / #{panel['title']}"
    variables, frames = first_with_rows(dashboard, panel)
    return ["#{title}: no rows"] unless frames

    chosen = variables.reject { |name, value| start(dashboard)[name] == value }
    puts "ok   #{title} (#{row_count(frames)} rows#{chosen.map { |name, value| ", #{name} #{value}" }.join})"
    rows = link_values(frames)
    [process_failure(title, dashboard, panel, variables)].compact +
      DashboardLink.of(panel).filter_map { |link| link_failure("#{title} / #{link.title}", link, variables, rows) }
  rescue StandardError => e
    ["#{title}: #{e.message}"]
  end

  # Returns [Array] the first variables of #tries that give the panel rows, and its frames; nil when
  # none do.
  def first_with_rows(dashboard, panel)
    tries(dashboard, panel).each do |variables|
      frames = frames_of(panel, variables)
      return [variables, frames] if row_count(frames).positive?
    end
    nil
  end

  # One process with rows is enough, as each panel may show what only some processes do, such as jobs.
  def process_failure(title, dashboard, panel, variables)
    processes = menu_processes(dashboard)
    return if processes.nil?
    return "#{title}: its process menu failed: #{processes.message}" if processes.is_a?(StandardError)
    return "#{title}: the process menu lists no process" if processes.empty?

    found = processes.find { |id| row_count(frames_of(panel, variables.merge("process" => id))).positive? }
    return "#{title}: no rows for any process of its menu" unless found

    puts "ok   #{title} (process #{found[0, 8]})"
    nil
  rescue StandardError => e
    "#{title}: for a process of its menu: #{e.message}"
  end

  # Returns [Array<String>] the ids of the processes that the dashboard's process menu lists, nil when it
  # has no process menu, or the error that its query raised, which each of its panels then reports.
  def menu_processes(dashboard)
    return @processes[dashboard] if @processes.key?(dashboard)

    menu = menus(dashboard).find { |variable| variable["name"] == "process" }
    @processes[dashboard] = (listed(menu, start(dashboard)) - ["all"] if menu)
  rescue StandardError => e
    @processes[dashboard] = e
  end

  # A link needs one row whose variables give the dashboard it opens something to show, as some rows
  # may have none, such as a query without a summary: on a dashboard of log entries, its log entries;
  # on another, the rows of a panel that reads a variable that the link sets from the row, or of any
  # panel when it sets none.
  def link_failure(title, link, variables, rows)
    opened = dashboards.find { |dashboard| dashboard["uid"] == link.dashboard_uid }
    return "#{title}: no dashboard #{link.dashboard_uid}" unless opened

    shown = shown_by(link, opened)
    return "#{title}: no panel of #{opened['title']} reads #{link.row_variables.join(', ')}" if shown.empty?

    usable = rows.select { |row| link.for?(row) }.first(LINK_ROWS)
    return "#{title}: no row has every value that the link uses" if usable.empty?

    found = usable.index do |row|
      opened_with = start(opened).merge(link.variables(variables, row))
      shown.any? { |panel| row_count(frames_of(panel, opened_with)).positive? }
    end
    return "#{title}: nothing on #{opened['title']} for any of #{usable.size} rows" unless found

    puts "ok   #{title} (found by row #{found + 1} of #{usable.size})"
    nil
  rescue StandardError => e
    "#{title}: #{e.message}"
  end

  # Returns [Array<Hash>] the panels of the opened dashboard that show what the link finds.
  def shown_by(link, opened)
    entries = panels(opened).find { |panel| panel["type"] == "logs" }
    return [entries] if entries
    return panels(opened) if link.row_variables.empty?

    panels(opened).select do |panel|
      sql = panel["targets"].map { |target| target["rawSql"] }.join("\n")
      link.row_variables.any? { |name| reads?(sql, name) }
    end
  end

  # Whether the SQL reads the variable, in any format, and not only one whose name starts with it.
  def reads?(sql, name) = sql.match?(/\$\{#{Regexp.escape(name)}(?::\w+)?\}/)

  # Returns [Integer] the rows that hold a value other than their time, as Grafana shows no data for a
  # query that returns only NULLs.
  def row_count(frames)
    frames.sum do |frame|
      fields  = frame.dig("schema", "fields") || []
      columns = (frame.dig("data", "values") || []).reject.with_index { |_, i| fields.dig(i, "type") == "time" }
      columns.empty? ? 0 : columns.transpose.count { |row| row.any? { |value| !value.nil? } }
    end
  end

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

  # The interval is the 30 seconds that every panel of rates has as its least, as Grafana would choose.
  def target_frames(target, variables)
    now      = (Time.now.to_f * 1000).to_i
    query    = target.merge(
      "rawSql" => interpolate(target["rawSql"], variables), "intervalMs" => 30_000, "maxDataPoints" => 500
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
    sql.gsub(/\$\{(\w+)(:sqlstring)?\}/) do
      value = variables.fetch(Regexp.last_match(1))
      Regexp.last_match(2) ? "'#{value.gsub("'", "''")}'" : value
    end
  end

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
    grafana_url:    ENV.fetch("GRAFANA_URL", "http://localhost:3301"),
    since_minutes:  Integer(ENV.fetch("SINCE", "30")),
    skip:           ENV.fetch("SKIP", "").split(",").map(&:strip)
  )
  failures = check.failures
  failures.each { |failure| warn("FAIL #{failure}") }
  exit(failures.empty? ? 0 : 1)
end
