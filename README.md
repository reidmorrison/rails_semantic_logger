# Rails Semantic Logger
[![Gem Version](https://img.shields.io/gem/v/rails_semantic_logger.svg)](https://rubygems.org/gems/rails_semantic_logger) [![Build Status](https://github.com/reidmorrison/rails_semantic_logger/workflows/build/badge.svg)](https://github.com/reidmorrison/rails_semantic_logger/actions?query=workflow%3Abuild) [![Downloads](https://img.shields.io/gem/dt/rails_semantic_logger.svg)](https://rubygems.org/gems/rails_semantic_logger) [![License](https://img.shields.io/badge/license-Apache%202.0-brightgreen.svg)](http://opensource.org/licenses/Apache-2.0) ![](https://img.shields.io/badge/status-Production%20Ready-blue.svg)

Rails Semantic Logger replaces the Rails default logger with [Semantic Logger](https://logger.reidmorrison.com/), so that Rails, your application code, and many common gems all log through structured logging instead of plain text.

When any large Rails application is deployed to production one of the first steps is to move to centralized logging, so that logs can be viewed and searched from a central location. That quickly falls apart when consuming human readable text logs:

- Log entries often span multiple lines (for example, stack traces), so unrelated lines end up interleaved in the centralized system.
- Complex regular expressions are needed to parse the text into machine readable fields for queries and alerts.
- Searches, alerts, and dashboards built on text are brittle: a small change to the logged text breaks them.
- Every log entry has a different format, making consistent searches difficult.

Switching to structured logging, or logs in JSON format, makes centralized logging in testing and production far more powerful. Rails Semantic Logger also collapses the several lines Rails normally logs per request into a single structured "Completed" line, while keeping every field (controller, action, status, durations, and so on) searchable.

## Installation

Add to your `Gemfile`:

~~~ruby
gem "rails_semantic_logger", "~> 6.0.0.beta1"
gem "semantic_logger", "~> 6.0.0.beta1"
gem "amazing_print" # optional, colorizes the structured payload
~~~

Then run `bundle install`. That is all that is required: Rails Semantic Logger automatically replaces the standard Rails logger and writes to the usual Rails log file.

Remove the following gems if present, they conflict with or duplicate what this gem already does: `lograge`, `rails_stdout_logging`, `rails_12factor`.

## Out of the box

With no configuration at all, Rails Semantic Logger:

- Writes to `log/<environment>.log`, the same file Rails uses, colorized when Rails colorized logging is enabled.
- Logs to **standard out** when you run `rails server` in development (unless daemonized) or with `--log-to-stdout`, so you see requests in your terminal, and, in every environment, under Sidekiq in server mode or a Delayed Job worker that prints to stdout, such as `rake jobs:work`.
- Logs to **standard error** when you run `rails console`, so log lines do not get mixed up with command return values.
- Replaces the multi-line Rails request log with a single structured "Completed" line.

## Configuring where logs go: the appenders block

An **appender** is a destination for log output: a file, standard out, a centralized log service, and so on. Declare the appenders you want in a single block. **The method name says _when_ the appender is created; the arguments say _where_ it writes and _how_ it is formatted.**

| Method | Created when… | Default destination |
|--------|---------------|---------------------|
| `add` | Always, during Rails initialization | (you must specify one) |
| `add_server` | Only when serving: `rails server` where Rails logs to stdout (in development unless daemonized, or with `--log-to-stdout`), Sidekiq in server mode, or a Delayed Job worker that prints to stdout (other servers call `RailsSemanticLogger.add_server_appenders` from `config.ru`, after `require_relative "config/environment"`) | `$stdout` |
| `add_console` | Only inside a `rails console` session | `$stderr` |

The arguments to all three are exactly the arguments to `SemanticLogger.add_appender`, so anything Semantic Logger can log to, any of these can declare.

> **Important:** As soon as you declare **any** appender in this block, Rails Semantic Logger stops adding **all** of its automatic appenders (the default `log/<env>.log` file, the standard-out logger under `rails server`, Sidekiq and a Delayed Job worker, and the standard-error logger in `rails console`). The block becomes the single source of truth for every destination.

A typical development setup, a color log file plus color to the screen while serving and in the console:

~~~ruby
config.rails_semantic_logger.appenders do |appenders|
  appenders.add(file_name: "log/#{Rails.env}.log", formatter: :color)
  appenders.add_server(formatter: :color)  # → $stdout, only when serving
  appenders.add_console(formatter: :color) # → $stderr, only inside rails console
end
~~~

On a container platform (Docker, Kubernetes, Heroku), log JSON to standard out and let the platform collect it:

~~~ruby
config.rails_semantic_logger.appenders do |appenders|
  appenders.add(io: $stdout, formatter: :json)
end
~~~

Because declaring an appender replaces the default file appender, JSON to stdout becomes the only destination, exactly what a container platform wants. Once logs are emitted as structured JSON, a centralized logging system can parse each field, including the nested `payload`, the named tags, and the duration, into a searchable hierarchy, so you can build searches, alerts, and dashboards against well-defined fields instead of brittle text matching.

See [Configuring appenders](https://logger.reidmorrison.com/rails#configuring-where-logs-go-the-appenders-block) for the full guide, including formatters, third-party destinations, the [container platform recipe](https://logger.reidmorrison.com/rails#production-on-a-container-platform-docker-kubernetes-heroku), and tuning what Rails logs.

## Documentation

For complete documentation see: https://logger.reidmorrison.com/rails

## Upgrading

v6 requires Semantic Logger v6, so upgrade both gems together. It also removes the appender options
that v5 deprecated (`format`, `ap_options`, `filter`, `add_file_appender` and `console_logger`), so
setting one now stops the application from starting. Before upgrading, run the install generator on
v5.4 to replace them, and check the changes that it makes and reports:

~~~shell
bin/rails generate rails_semantic_logger:install
~~~

See [Upgrading to v6](https://logger.reidmorrison.com/rails-upgrading#upgrading-to-v6) for Rails Semantic Logger, and
[Upgrading to Semantic Logger v6](https://logger.reidmorrison.com/upgrading.html#upgrading-to-semantic-logger-v6).

The way appenders (log destinations) are configured changed in v5. See the
[v4 to v5 migration guide](https://logger.reidmorrison.com/rails-upgrading#migrating-from-v4-to-v5) for the
before/after mapping, and [Migrating from earlier versions](https://logger.reidmorrison.com/rails-upgrading#migrating-from-earlier-versions)
for older releases.

## New Versions of Rails, etc.

The primary purpose of the Rails Semantic Logger gem is to patch other gems, primarily Rails, to make them support structured logging through Semantic Logger.

When new versions of Rails and other gems are published they often make changes to the internals, so the existing patches stop working.

Rails Semantic Logger survives only when someone in the community upgrades to a newer Rails or other supported libraries, runs into problems, 
and then contributes the fix back to the community by means of a pull request.

Additionally, when new popular gems come out, we rely on the community to supply the necessary patches in Rails Semantic Logger to make those gems support structured logging.

## Supported Platforms

Ruby 3.2 or later, Rails 7.2 or later, and Semantic Logger v6. Sidekiq 7 and 8 are supported. The tested combinations are in the [CI workflow](https://github.com/reidmorrison/rails_semantic_logger/blob/main/.github/workflows/ci.yml).

## Author

[Reid Morrison](https://github.com/reidmorrison)

[Contributors](https://github.com/reidmorrison/rails_semantic_logger/graphs/contributors)

## Versioning

This project uses [Semantic Versioning](http://semver.org/).
