require "rails/generators"
require_relative "../install/install_generator"
require_relative "observability_settings"

module RailsSemanticLogger
  module Generators
    # Adds a local observability stack to a Rails application, for development:
    #
    #   bin/rails generate rails_semantic_logger:observability
    #
    # It writes the stack (compose.observability.yml, the OpenTelemetry Collector config, and Grafana's
    # data source and dashboards under observability/) and a `semantic_logger:traffic` task that sends
    # sample data. It runs rails_semantic_logger:install, which lists each environment's appenders, then
    # adds the OTLP appenders to the development ones, sending the application's logs and metrics to the
    # Collector. It adds no OTLP appender to any other environment.
    #
    # The generator knows only the application it runs in and where each file goes. What the stack
    # runs, and the dashboards' queries, belong to the templates.
    class ObservabilityGenerator < ::Rails::Generators::Base
      DEVELOPMENT = "config/environments/development.rb".freeze
      OTLP_KINDS  = %i[logs metrics].freeze

      source_root File.expand_path("templates", __dir__)

      desc "Add a local OpenTelemetry Collector, ClickHouse and Grafana stack for the development logs and metrics."

      def create_stack
        copy_file "compose.observability.yml"
        directory "observability"
      end

      def create_traffic_task
        copy_file "lib/tasks/semantic_logger.rake"
      end

      # Writes each environment's appenders explicitly, unless the application declares its own.
      def install
        invoke InstallGenerator, [], options.merge(observability_hint: false)
      end

      def configure_development
        # `rails destroy` must not delete development's settings.
        return if behavior == :revoke

        config   = development_config
        unhinted = AppendersBlock.without_observability_hint(config)
        settings = ObservabilitySettings.new(unhinted)
        @missing = missing_otlp(settings)
        warn_without_internal_metrics(settings)
        if @missing.empty?
          # There are no appenders to add, but the hint to run this generator is out of date.
          unless unhinted == config
            create_file(DEVELOPMENT, unhinted, force: true, verbose: false)
            say_status :update, "#{DEVELOPMENT}: remove the hint to run this generator"
          end
          @sends_to_otlp = @sometimes.empty?
          say_status :skip, "#{DEVELOPMENT} already sends its logs and metrics to OTLP", :yellow if @sends_to_otlp
          return
        end

        name = settings.names_application? || application_settings.names_application? ? "" : application_setting
        text = settings.with_appenders_added(after: name.empty? ? "" : "\n#{name}") do |indent, variable|
          otlp_appenders("#{indent}  ", variable)
        end
        # Declarations add up, so the OTLP appenders can have a block of their own.
        text ||= settings.with_block("#{otlp_block}#{name}#{"\n" unless name.empty?}") if declares_appenders?(settings)

        if text
          @added         = true
          @sends_to_otlp = @sometimes.empty?
          create_file(DEVELOPMENT, text, force: true, verbose: false)
          say_status :update, DEVELOPMENT
        elsif options[:pretend]
          # The install step only pretended to write development's block, so there is none to show.
          say_status :update, "#{DEVELOPMENT}: the OTLP appenders, in the appenders block that " \
                              "rails_semantic_logger:install writes, if it writes one"
        else
          say_status :error, "#{DEVELOPMENT}: #{unadded(settings)}:\n#{otlp_appenders('  ', 'appenders')}", :red
        end
      end

      def show_next_steps
        return if behavior == :revoke || options[:pretend]

        unless @sends_to_otlp
          steps = []
          steps << "add the OTLP appenders above" unless @added || @missing.empty?
          if @sometimes.any?
            steps << "make it always send its #{@sometimes.join(' and ')} to OTLP (see the warning above)"
          end
          say "\nDevelopment #{@sometimes.any? ? 'may not always send' : 'does not send'} to the stack yet: " \
              "#{steps.join(', and ')}, then start it with `docker compose -f compose.observability.yml up -d`."
          return
        end

        say <<~TEXT

          Start the stack and send sample data, then open Grafana at http://localhost:3301:

            docker compose -f compose.observability.yml up -d
            bin/rails semantic_logger:traffic

          Everything the application logs and records in development (the server, the console, jobs and
          tasks) now goes to the stack as well.
          This is for development only. For what each dashboard shows, and for production, see
          https://logger.reidmorrison.com/rails-observability.html
        TEXT
      end

      private

      # Returns [Array<Symbol>] the OTLP appenders, of :logs and :metrics, that development has none
      # of, in its own settings or in config/application.rb. Says which ones it may have only
      # sometimes, and in which file, and remembers them: it adds none of those, which could send twice.
      # An OTLP appender of config/application.rb that plainly applies only in other environments, such
      # as one inside `if Rails.env.production?`, is not development's.
      def missing_otlp(settings)
        always     = settings.sends_to_otlp | application_settings.sends_to_otlp
        mentions   = {
          DEVELOPMENT                   => settings.mentions_otlp,
          InstallGenerator::APPLICATION => application_settings.mentions_otlp_in_development
        }
        @sometimes = mentions.values.flatten.uniq - always
        mentions.each { |path, kinds| warn_sometimes(path, kinds - always) }
        OTLP_KINDS - always - mentions.values.flatten
      end

      def warn_sometimes(path, sometimes)
        return if sometimes.empty?

        # Its metric appender may not send Semantic Logger's own metrics, which its dashboard reads.
        if sometimes.include?(:metrics)
          internal = " For the Semantic Logger dashboard, its `metric: :otlp` appender must send Semantic " \
                     "Logger's own metrics: one in the appenders block does unless it says " \
                     "`internal_metrics: false`, one that SemanticLogger.add_appender adds needs " \
                     "`internal_metrics: true`."
        end
        say_status :warn, "#{path} may send development's #{sometimes.join(' and ')} to OTLP only sometimes, such " \
                          "as under a condition or only while serving: no OTLP appender was added for them, as " \
                          "another could send them twice.#{internal}", :yellow
      end

      # Why it could not add the OTLP appenders to development, and where to add them.
      def unadded(settings)
        if declares_appenders?(settings)
          return "found no `.configure do` block to add the OTLP appenders to. Add them in a " \
                 "config.rails_semantic_logger.appenders block"
        end

        "found no appenders block that always applies to add the OTLP appenders to. Add them in a " \
          "config.rails_semantic_logger.appenders block that also lists the default appenders, since a " \
          "block of only these turns off the default log file and screen output"
      end

      # Warns when development always sends its metrics to OTLP but no such appender sends Semantic
      # Logger's own metrics, which the Semantic Logger dashboard reads. The generator leaves an existing
      # OTLP metric appender as it is. An appender that sends only sometimes is warned about in
      # #missing_otlp.
      def warn_without_internal_metrics(settings)
        return unless (settings.sends_to_otlp | application_settings.sends_to_otlp).include?(:metrics)
        return if settings.sends_internal_metrics? || application_settings.sends_internal_metrics?

        say_status :warn, "The application already sends its metrics to OTLP, but not Semantic Logger's own: " \
                          "its `metric: :otlp` appender needs `internal_metrics: true` for the Semantic Logger " \
                          "dashboard", :yellow
      end

      # Returns [String] the name the logs and metrics carry as service.name: the application's module
      # name, underscored, such as "my_shop".
      def application_name
        ::Rails.application.class.module_parent_name.underscore
      end

      def application_setting
        <<~RUBY.lines.map { |line| "  #{line}" }.join
          # The service.name of the logs and metrics sent to the observability stack.
          config.semantic_logger.application = #{application_name.inspect}
        RUBY
      end

      # The OTLP appenders, as lines of the appenders block whose block variable is `name`.
      def otlp_appenders(indent, name)
        <<~RUBY.lines.map { |line| line == "\n" ? line : "#{indent}#{line}" }.join.

          # Send the #{(@missing || OTLP_KINDS).join(' and ')} to the local observability stack in compose.observability.yml:
          # the OpenTelemetry Collector on localhost:4318, ClickHouse, and Grafana on http://localhost:3301.
          # Added by `bin/rails generate rails_semantic_logger:observability`.
        RUBY
          then { |comment| comment + otlp_lines(indent, name) }
      end

      # The OTLP appenders that development does not send to yet: all of them, unless it already sends
      # its logs or its metrics. The metrics include Semantic Logger's own, for its dashboard, as a metric
      # appender declared in the appenders block sends them by default.
      def otlp_lines(indent, name)
        lines = {
          logs:    "#{name}.add(appender: :otlp)\n",
          metrics: "#{name}.add(metric: :otlp, interval: 10)\n"
        }
        (@missing || OTLP_KINDS).map { |kind| "#{indent}#{lines.fetch(kind)}" }.join
      end

      # When the application declares its appenders in config/application.rb, development adds the
      # OTLP appenders to them in a block of its own.
      def otlp_block
        appenders = otlp_appenders("    ", "appenders").delete_prefix("\n")
        "  config.rails_semantic_logger.appenders do |appenders|\n#{appenders}  end\n\n"
      end

      def development_config = read(DEVELOPMENT)

      # Whether development or config/application.rb always declares appenders in a form other than an
      # appenders block of development's that it can add to, such as a block with braces, so that a block
      # of only the OTLP appenders adds to them. Not when they are declared only under a condition: the
      # OTLP block would turn off the default appenders where it does not hold.
      def declares_appenders?(settings)
        settings.always_declares_appenders? || application_settings.always_declares_appenders?
      end

      def application_settings = ObservabilitySettings.new(read(InstallGenerator::APPLICATION))

      def read(path)
        file = File.join(destination_root, path)
        File.exist?(file) ? File.read(file) : ""
      end
    end
  end
end
