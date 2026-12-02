require "uri"

# A link from a panel to a dashboard: which dashboard it opens, and the variables that it sets there.
class DashboardLink
  # The values that Grafana fills in from the row or series that was clicked.
  ROW_VALUE = /\$\{__(?:data\.fields|field\.labels)\.(\w+):percentencode\}/
  # A variable of the panel's dashboard, passed on as it is.
  PASSED_ON = /\A\$\{(\w+):queryparam\}\z/

  attr_reader :title

  # Returns [Array<DashboardLink>] the links of the panel's series and of its columns.
  def self.of(panel)
    config    = panel.fetch("fieldConfig", {})
    overrides = config.fetch("overrides", []).flat_map { |override| override["properties"] }
    links     = overrides.select { |property| property["id"] == "links" }.flat_map { |property| property["value"] }
    [*config.dig("defaults", "links"), *links].map { |link| new(title: link["title"], url: link["url"]) }
  end

  def initialize(title:, url:)
    @title        = title
    @path, @query = url.split("?", 2)
  end

  # Returns [String] the uid of the dashboard that the link opens.
  def dashboard_uid = @path[%r{\A/d/([^/]+)}, 1]

  # Returns [Array<String>] the names of the variables that the link sets from the row clicked.
  def row_variables
    @query.split("&").filter_map { |part| part[/\Avar-(\w+)=.*#{ROW_VALUE}/o, 1] }
  end

  # Whether the row has every value that the link uses. Without one the link would leave its filter
  # empty, which matches every entry.
  def for?(row) = @query.scan(ROW_VALUE).flatten.none? { |name| row.fetch(name).to_s.empty? }

  # Returns [Hash] the variables that the link sets, given those of its panel's dashboard, and the values
  # of the row. The time range, the only other part of a link, is not a variable.
  def variables(current, row)
    @query.split("&").each_with_object({}) do |part, variables|
      if (name = part[PASSED_ON, 1])
        variables[name] = current.fetch(name)
      elsif part.start_with?("var-")
        name, value     = part.delete_prefix("var-").split("=", 2)
        value           = value.gsub(ROW_VALUE) { URI.encode_www_form_component(row.fetch(Regexp.last_match(1)).to_s) }
        variables[name] = URI.decode_www_form_component(value)
      end
    end
  end
end
