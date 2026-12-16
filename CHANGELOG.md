# Change Log

All notable changes to this project will be documented in this file.
This project adheres to [Semantic Versioning](http://semver.org/).

## [6.0.0] - 2026-12-15

The first release of v6: everything listed under 6.0.0.beta1 below, and the fixes since then listed
here. See [Upgrading to v6](https://logger.reidmorrison.com/rails-upgrading.html#upgrading-to-v6).

### Changed

- Requires Semantic Logger 6.0.0 or later (`~> 6.0`), rather than 6.0.0.beta1 or later
  (`~> 6.0.beta1`). Semantic Logger's [CHANGELOG](https://github.com/reidmorrison/semantic_logger/blob/main/CHANGELOG.md)
  lists its fixes since 6.0.0.beta1.

### Fixed

- Rails 8.2: read the Action Cable worker pool from the server's WebSocket server
  (`ActionCable.server.websocket_server`), which holds it from Rails 8.2, as
  `ActionCable.server.worker_pool` is deprecated: while a WebSocket connection was open, each
  collection of the metrics logged Rails' deprecation warning. A WebSocket server that the
  application gives with `config.action_cable.websocket_server`, and that has no worker pool, reports
  only `rails.action_cable.connection.count`, rather than raising `NoMethodError`.

## [6.0.0.beta1] - 2026-12-12

### Breaking changes

- Requires Semantic Logger v6, 6.0.0.beta1 or later (`~> 6.0.beta1`): the two gems keep their major
  versions in step. See [Upgrading to Semantic Logger
  v6](https://logger.reidmorrison.com/upgrading.html#upgrading-to-semantic-logger-v6): it records a
  `metric:` at every log level once a metric appender is added, and its metric appenders send a
  snapshot each interval. Rails Semantic Logger's own
  [Upgrading to v6](https://logger.reidmorrison.com/rails-upgrading.html#upgrading-to-v6) describes
  what changes for a Rails application.
- Remove the appender options deprecated in v5: `config.rails_semantic_logger.format`, `ap_options`,
  `filter`, `console_logger` and `add_file_appender`. Setting one now raises `NoMethodError`, which
  names the generator that converts them, `rails generate rails_semantic_logger:install`, except
  while `rails generate` runs, so that the generator can load the application. The generator also
  removes them from a file whose appenders are always declared, where they had no effect. Declare
  the destinations instead, in `config.rails_semantic_logger.appenders`, with the formatter, filter
  and Amazing Print options on each appender. Without an appenders block the defaults are unchanged:
  `log/<environment>.log` in color (plain text when `config.colorize_logging` is false), and the
  screen under `rails server`, Sidekiq and `rails console`. An application that set
  `add_file_appender = false` or `console_logger = false` must declare all its appenders in the
  block, including those it added with `config.semantic_logger.add_appender`: declaring any turns
  off the default file appender and the default screen appenders, which `console_logger` also
  controlled under `rails server` and Sidekiq, while deleting the line alone brings back
  `log/<environment>.log`, or the screen output. The deprecator,
  `Rails.application.deprecators[:rails_semantic_logger]`, stays registered, so configuration that
  silences it keeps working.
- `rails generate rails_semantic_logger:install`, added in 5.4: where the environment's
  `config.logger` wrote to standard output, as `config/environments/production.rb` does from Rails
  7.1, and no appender that the application added already writes to the screen, the appenders block
  that it writes now logs to standard output, with the formatter that the environment's deprecated
  `format` names, or else `:default`, and its `filter`, rather than to its log file, such as
  `log/production.log`, as 5.4's block did, and as Rails Semantic Logger does without a block. The
  block lists the log file and the screen appenders commented out: uncomment the log file to keep
  writing it. An application that ran 5.4's generator should delete any call on `config.logger` that
  5.4 left, such as `config.logger.level = :info`, which fails, as `config.logger` is nil while the
  settings run (running the generator again removes it), and the block that 5.4 wrote into an
  environment that loads another one with `load` or `eval`, or by a path such as
  `Rails.root.join("config/environments/production")`: both blocks apply, so each entry is written
  twice.
- A declared appender option that Semantic Logger refuses, such as a misspelled one or one of the
  wrong type, raises and stops the boot, as does one that the internal logger refuses: a
  configuration error is fatal. Rails Semantic Logger used to rescue it, raise the log level to
  `:warn` and write the logs to `$stderr` only, so that the application started with most of its
  logging lost. A log file that cannot be opened or written still falls back to `$stderr`.
- Action Controller and Active Job get a logger of their own, `ActionController::Base` and
  `ActiveJob::Base`, in place of `Rails.logger`, unless the application configured one with
  `config.action_controller.logger` or `config.active_job.logger`. Active Job's entries, including
  what a job logs through its own `logger`, are named `ActiveJob::Base`, and the exceptions that a
  request raised, which `ActionDispatch::DebugExceptions` logs (such as `404 Not Found`), and the
  entries of a controller without a logger of its own, such as an `ActionController::Metal` one, are
  named `ActionController::Base`, rather than `Rails`; `Rails.logger.level` no longer applies to
  them: set their own logger's level. A controller under `ActionController::Base` already logged
  through its own logger.
- Active Storage logs through a logger of its own, `ActiveStorage`, rather than `Rails.logger`: to
  log less from Active Storage, set the level of its logger. An application that sets
  `config.active_storage.logger` must give it a Semantic Logger logger, such as
  `SemanticLogger["Storage"]`: any other logger breaks its entries and its metrics.
- `SemanticLogger.backtrace_cleaner`, which was `Rails.backtrace_cleaner` itself, is now a
  `RailsSemanticLogger::BacktraceCleaner` that wraps it, and has only `#clean(backtrace)`: add
  silencers and filters to `Rails.backtrace_cleaner`, as
  `config/initializers/backtrace_silencers.rb` does, rather than to
  `SemanticLogger.backtrace_cleaner`.
- Semantic Logger's reports of its own problems, such as an appender that fails to write, go to the
  log file at `:warn` and above only: the default one, or else the first file declared with
  `appenders.add(file_name: ...)` that does not say `internal_logger: false` or `append: false` (or
  nil), to which Rails Semantic Logger gives Semantic Logger v6's `internal_logger:` option. They
  are written with the file's reopen, retry and permission options, in its format when that is a
  Symbol or Hash, and otherwise in the default format. They were logged at the application's log
  level, so a log file at `:trace` also had Semantic Logger's own entries, such as
  `Flushing appender`. To send them elsewhere, give another appender `internal_logger: true` in the
  appenders block, or the log file `internal_logger: false`, which leaves them to the next file
  declared, or else to `$stderr`; or call `SemanticLogger.set_internal_logger`, such as
  `SemanticLogger.set_internal_logger(io: $stdout)`, from an initializer.
- Remove the support for Sidetiq, which has not been maintained since 2016: its logger is no longer
  replaced.
- Remove the unused `extensions/active_support/tagged_logging.rb`, which Rails Semantic Logger never
  loaded.

### Log output changes

- No entry logs `allocations` any more: Action Controller's `Completed`, Action View's `Rendered`
  and `Rendered layout`, and each Active Record query no longer have it in their payload. The count
  was the whole process's, so in a process that runs several threads, such as Puma or a job worker,
  it included what the other threads allocated meanwhile. Rails took it out of its own log for this
  reason in 7.2 ([rails/rails#51770](https://github.com/rails/rails/pull/51770)), and logs the time
  spent in garbage collection instead, which this gem logs as `gc_time`.
- Log `gc_time`, the milliseconds that the process spent in garbage collection while the work ran,
  on the entries that time a run of application code, as Action Controller's `Completed` and Action
  View's `Rendered` already do: Action Cable's `Performed` and `Failed to perform`, Action Mailer's
  `processed outbound mail`, Sidekiq's `Completed #perform`, `Interrupted #perform` and
  `Skipped #perform`, Delayed Job's `Completed #perform`, and Active Job's `Performed` and
  `Error performing`, as well as the entry of an Active Job Continuation step that completed, was
  interrupted or raised. Like the count of allocations, it is the whole process's, but it is in the
  same unit as the entry's duration, so it shows when a garbage collection pause made the work slow.
- `config.active_record.verbose_query_logs`, `config.active_job.verbose_enqueue_logs` and, on Rails
  8.1+, `ActionDispatch.verbose_redirect_logs` record each entry's call site, at any level, instead
  of adding `source` to its payload, now that Semantic Logger v6 records a call site that a log call
  supplies whatever `call_site_level` is. The text formatters write the call site after the thread,
  such as `[1234:puma 1 user.rb:12 User.recent]`, the `:json` formatter as `file`, `line`, and
  `method`, and the OpenTelemetry formatter as `code.file.path`, `code.line.number`, and
  `code.function.name`, where the payload had `source: "app/models/user.rb:12:in 'User.recent'"`.
  The `file` is the full path, as for every call site, where `source` was relative to `Rails.root`.
  A query or job with no application code behind it before Rails took over, as when Rails renders an
  action's template once the action has returned, or performs a job from its queue, no longer names
  the application code further out, such as an `around_action`, that did not cause it: the query
  records no call site, and the job its `#perform`. These options record the call site whatever
  `call_site_level` is, even `nil`: turn an option off to leave its call sites out.
- Development still records the call site of every entry, now that Semantic Logger v6 records the
  call sites of the entries at `:error` and above by default: `SemanticLogger.call_site_level` is
  set to `:trace` before the application's configuration is read, rather than only while it was
  `nil`, so it replaces a level set before then, such as by a gem or above the application's class
  in `config/application.rb`. Set another level, or `nil`, in `config/application.rb`,
  `config/environments/development.rb`, or an initializer. Other environments keep Semantic Logger's
  `:error`. `rails console` lowers it to the console's log level only while the application kept the
  level it started with, so it no longer overrides one that the application set, `nil` included.
- The entries that Rails' own text log subscribers log, with
  `config.rails_semantic_logger.semantic = false`, and those of other gems'
  `ActiveSupport::LogSubscriber`s, record the application code behind them as their call site, such
  as the template that ran a query, or none, rather than the subscriber's own frame, such as
  `log_subscriber.rb:158 ActiveSupport::LogSubscriber#info`. Rails' `Started` line records none, as
  it does with `semantic` on. Nor does any entry, whether this gem's subscribers or Rails' log it,
  that is logged while the router dispatches a request, such as Rails' `Completed` line, or an
  exception that Rails raised while it ran the route, when no application code inside the route is
  behind it: the application's Rack middleware around the router did not cause it.
- An exception's backtrace with no application frames, such as that of
  `ActionController::InvalidAuthenticityToken`, is logged with the framework's frames shortened by
  the application's backtrace cleaner, as in Rails' log, such as `actionpack (8.1.4) lib/...`,
  rather than with the absolute path of every gem.
- Action Controller: the values of its other entries are in the payload, not the message, named as
  Rails 8.1's structured events name them: the `filter` of
  `Filter chain halted as a callback rendered or redirected`, the `unpermitted_keys` (was `keys`) of
  `Unpermitted parameters`, and the `exception_class`, `exception_message` and `exception_backtrace`
  (were `exception` and `backtrace`) of `rescue_from handled exception`. `Sent data` logs the file's
  name as `filename` (was `file_name`). `Path relative URL redirect detected` logs the URL only in
  its payload's `url`, and on Rails 8.2 the CSRF warnings are `CSRF request blocked` and
  `Cross-origin JavaScript request blocked`, with Rails' message, which can name the request's
  origin, in the payload's `message`.
- Action Controller: the fragment cache entries log the expanded key, as Rails' log does, such as
  `views/pages/home:5f66.../home-orders`, rather than the key's Array, in the payload's `key` (a
  cached page's in `path`), rather than in the message, which is fixed text, such as
  `Read fragment`.
- Action Controller: the `Filter chain halted`, `rescue_from`, `Sent file`, `Sent data`, fragment
  and page cache, and path relative redirect entries are named after the controller that processes
  the action, as the request's other entries are, rather than `Rails`, so that a controller's logger
  level silences them too. When an action processes another controller's action in the same thread,
  the outer action's later entries are named after the outer controller again.
  `Unpermitted parameters` is named after the controller that its event names. An entry logged once
  the action has returned, such as while its body streams, is named `ActionController::Base`.
- Action Controller: the `Completed` payload no longer includes the action's `exception_object`,
  which a text log printed as the exception's `inspect`. As in Rails' log, the exception is logged
  on its own entry when `ActionDispatch::DebugExceptions` renders it: not when it raises it again
  (`show_exceptions` is `:none`, or `:rescuable` for an exception that is not), nor for a rescued
  response with `config.action_dispatch.log_rescued_responses = false`.
- Action Controller: `ActionController::Parameters` in the `Completed` payload are logged as a Hash
  without the internal params (`controller`, `action`, `format`, `_method`, `only_path`), and every
  uploaded file in the params, at any depth, is logged as its `inspect`, not only a top-level
  `file`.
- Action Dispatch: log a redirect declared in the routes, such as
  `get "/old", to: redirect("/new")`, as one `Redirected to` entry, as Action Controller logs a
  `redirect_to`, with `location`, `status` and `status_name` in the payload, as Rails 8.1's
  structured event names them, and the time it took as the entry's `duration`, at `:info`, through
  `ActionController::Base.logger`, which Rails 8.2's own subscriber logs it through too. Rails'
  `ActionDispatch::LogSubscriber` was not replaced, so it was logged as the text lines
  `Redirected to <location>` and `Completed 301 Moved Permanently in 0ms` through the Rails logger.
  On Rails 8.1+ with `ActionDispatch.verbose_redirect_logs`, the line of the routes that declares
  the redirect is the entry's call site, at any level, rather than a `↳` line. Its subscriber is
  silenced while `ActionController::Base.logger` does not log `:info`. The redirect's request is
  already recorded in `http.server.request.duration`, with its route and status, so it adds no
  metric. A redirect whose block raised is not logged, as it redirected nowhere. In an application
  that loads only `ActionController::API`, the first route redirect loads `ActionController::Base`,
  as on Rails 8.2.
- Action View: payload fields are named as Rails 8.1's structured events name them, and the
  `Rendering` entries are logged as the `Rendered` ones are. The `Rendering`, `Rendered`,
  `Rendering layout` and `Rendered layout` entries log the template or partial as `identifier` (was
  `template` or `partial`), a partial's cache hit as `cache_hit` (was `cache`), and the layout it
  renders within as `layout` (was `within`), now also on the `Rendering` entries and a collection's
  `Rendered` entry, which left it out. The `Rendering` entries are logged at the level of the
  `Rendered` ones, so that `config.rails_semantic_logger.rendered = true` shows both at `:info`;
  they were always logged at `:debug`.
- Active Record: a query's entry no longer carries a backtrace of its own: its call site says where
  the query ran, the file, line, and method of the application code that ran it. It carried that
  code's backtrace while `SemanticLogger.backtrace_level` was `:debug` or below, which Semantic
  Logger v6 deprecates and no longer sets by default. With the deprecated level set, the entry gets
  the backtrace that Semantic Logger captures, which starts in Active Support. An entry without a
  call site, such as one outside development while `verbose_query_logs` is off, or for a query that
  no application code ran, as in a migration, names no file and line, as Semantic Logger v6 leaves
  them out for `call_site: false`. Outside development, set
  `config.semantic_logger.call_site_level = :debug` to record the call site of each query.
- Active Record: log a strict loading violation, which Active Record reports instead of raising
  while `config.active_record.action_on_strict_loading_violation = :log`, at `:warn` rather than
  `:debug`, with where it happened, whatever `verbose_query_logs` and `call_site_level` are, so that
  the N+1 queries it stands for are seen in production. It names the association as `name` (was
  `association`), as Rails 8.1's structured event does.
- Active Record: a bind value that is not filtered, such as an Array, or any value while
  `config.filter_parameters` holds a Proc, is logged as it is rather than turned into a String.
- Active Job: each message is fixed text that names only the job's class, its queue and a step, such
  as `Performed ReportJob from Async(reports)`, so that entries can be grouped and searched by
  message. The values that Rails writes into its messages are in the payload, or in the entry's own
  fields: the job id (`job_id`), the time it took (the entry's `duration`, which OTLP sends as
  `semantic_logger.duration_ms` and a text log prints before the message, rather than a payload
  `duration`), the exception (the entry's `exception`), the attempts (`executions`), the wait
  (`wait_seconds`), the step's cursor, and the counts of `perform_all_later`. A job is performed
  `from` its queue, such as `from Async(reports)`, rather than `to` it, and "Retrying", "Stopped
  retrying", "Discarded", "Interrupted", "Resuming" and the Continuation step messages name no
  queue. Update a log search or alert that matches the old text.
- Active Job: payload fields are named as Rails 8.1's structured events name them: `wait_seconds`
  (was `wait`), `step` (was `step_name`), `cursor` (was `step_cursor`), and the `job_count` (was
  `total_count`) and new `failed_enqueue_count` and `enqueued_classes` of `perform_all_later`. New
  fields record what only the message said: `aborted: true` when a callback halted the enqueue or
  the perform, `resumed` when a step starts, and `interrupted: true` when a step is interrupted.
- Active Job: every entry logged while a job performs, what the job logs itself included, has the
  named tags `job_class` and `job_id`, rather than the positional tags of the job's class and its
  id.
- Active Job: the job's `arguments` are logged only on the enqueue and `Performing` entries, as
  Rails logs them, and only when the job has arguments and logs them: `Performed`,
  `Error performing`, retries, discards, interrupts, resumes and steps no longer log them, and a job
  with no arguments, or whose class sets `log_arguments = false`, has no `arguments` field, rather
  than an empty one.
- Active Job: the `arguments` payload is JSON on one line, such as `[7]`, so that a text log entry
  stays on one line, where it was pretty-printed across several lines. A binary String whose bytes
  are UTF-8 text, such as one read with `File.binread`, keeps that text, where each of its bytes
  above 0x7F was replaced. A Symbol or a Hash key that is not valid UTF-8 has those bytes replaced,
  as a String has, and a Float that is not finite, such as `NaN`, is logged as a String: the entries
  of a job whose arguments held one were left out, with Active Support's "Could not log" error.
- Active Job: the `scheduled_at` payload is to the nanosecond, as Active Job serializes it, so that
  a text log no longer prints the fraction of a scheduled time as a Rational, such as
  `2026-11-25 20:12:19 25987828349485859949/70368744177664000000 UTC`.
- Active Job: the `adapter` is named as Rails names it (`ActiveJob.adapter_name`), so an adapter
  that defines `queue_adapter_name` is logged under that name, as `perform_all_later` already was.
- Action Mailer: the time a delivery or a mailer action took is the entry's own `duration`, as every
  other component's is, rather than a payload `duration` and text in the message, and the message id
  is only in the payload's `message_id`: `Delivered mail <abc@mail> (4.2ms)` is now
  `Delivered mail`, `Error delivering mail <abc@mail> (4.2ms)` is now `Error delivering mail`,
  `Skipped delivery of mail <abc@mail> as ...` is now `Skipped delivery of mail as ...`, and
  `UserMailer#welcome: processed outbound mail in 4.2ms` is now
  `UserMailer#welcome: processed outbound mail`.
- Action Mailer: a failed delivery (`Error delivering mail`) is logged at `:error` whatever the
  logger's level, where it was logged only while Action Mailer's logger logged at `:debug`. A
  delivery that succeeded or was skipped is still logged, at `:info`, only while the logger logs
  `:debug`, as Rails logs it, and the mail's `subject`, addresses (`to`, `from`, `cc`, `bcc`),
  `date` and encoded `mail` only while it logs `:debug`, so that below `:debug` a failed delivery
  names the mail by its `message_id` alone.
- Action Mailer: the mailer's `args` are no longer logged, as Rails never logs them, and they could
  hold secrets that `config.filter_parameters` does not redact.
- Action Mailer: the payload leaves out the fields that the event lacks, rather than logging them as
  `nil`, such as `subject` and `to` on the `processed outbound mail` entry.
- Action Cable: log structured entries rather than Rails' text, at the levels Rails logs them: a
  fixed message, its values in the payload (`channel_class`, `action`, `broadcasting`,
  `connection_identifier`, a subscription's `subscription_identifier`, and a request's `method`,
  `path`, `ip` and `websocket`), the time it took as the entry's `duration` (an action performed, a
  message transmitted or broadcast, a connection that finished), and an exception as the entry's
  exception, in one entry rather than its message and its backtrace in two. The data that a channel
  transmits, that is broadcast, or that an action receives is logged at `:debug`, where Rails logs
  it, filtered by `config.filter_parameters` before anything else: as a Hash (`data`, a broadcast's
  message included, as Action Controller's CSRF entries log `message` as a String) only while it is
  a small Hash (plain values, and an `inspect` of at most 300 characters), and otherwise as text
  (`data_text`), cut short at 300 characters as Rails cut short the whole message, with the length
  of the whole text (`data_length`): an Array, a number or another value alone, or a large or other
  Hash as its `inspect`, and a String alone (such as a Turbo Stream's HTML), which cannot be
  filtered, as it is. So a field always holds one type, whatever the data. A subscription's
  identifier is bounded the same way, as `subscription_identifier` (or
  `subscription_identifier_text` and `subscription_identifier_length`), not `identifier`, which
  Action View logs as a String; one that is not the JSON of a Hash is logged only as
  `subscription_identifier_text` `[FILTERED]`. An action that raised is logged as
  `Failed to perform ChatChannel#speak`, with its `exception_class`, rather than as performed; the
  exception itself is logged once, by `Could not execute command`, or on Rails 8.2 in Rails' own
  text line about the message. A command or a message that a client sent is no longer logged in an
  error entry, as it may hold a secret: only its command's name (`command_name` while it is a String
  of at most 300 characters, otherwise `command_name_text` and `command_name_length`, not `command`,
  which MongoDB's entries log as a Hash) and the subscription that it names. The names that a client
  sends, the channel of a subscription class not found and an action that a channel cannot process,
  are bounded the same way (`channel_class` or `channel_class_text`, `action` or `action_text`, with
  their `_length`). The actions, transmissions, subscription confirmations and rejections, and
  broadcasts are logged from the events that Action Cable instruments, so they are not built at all
  below `:debug`, and carry the connection's log tags (`config.action_cable.log_tags`, and those
  that `connect` adds), as Rails' lines did, wherever they happen; a broadcast, made by the server,
  carries none. Rails 8.2 moved the WebSocket to `ActionCable::Server::Socket` and changed how it
  handles commands and streams: its request's start, upgrade, end and WebSocket errors are
  structured, but it still logs as text a message that it could not handle
  (`dispatch_websocket_message`), a refused origin, a registered connection, what its subscriptions
  log, and the streams that `stream_from` starts and `stop_stream_from` stops (the streams that a
  channel stops when it unsubscribes are structured). A WebSocket message that is not a String is
  logged as `Couldn't handle non-string message`, with its `message_class`, on every Rails version.
  Each entry records the application code behind it as its call site, or none: for `Performed` and
  `Failed to perform`, the channel's action; for a message transmitted, a subscription confirmed or
  rejected, a broadcast and a stream, the code that made it; for an error entry, where the exception
  was raised; and for an entry about a connection, such as `Started`, none. Code that only wraps a
  command, such as a connection's `around_command`, is never taken as the call site of an entry
  logged while the command runs.
- Active Storage: log its service operations (upload, download, delete, delete by prefix, exist,
  URL, mirror) and previews as structured entries, at the levels Rails logs them at, rather than as
  text. Rails wrote the service, the key, the prefix, the checksum, whether the file exists and the
  URL into its text: each entry's message is now fixed text, such as `Uploaded file`, with those
  values in the payload (`service`, `key`, `prefix`, `checksum`, `exist`, `url`), named as Rails
  8.1's structured events name them, and the time taken as the entry's `duration`. An operation that
  raised, which Rails logged as if it had succeeded, is logged at the same level with the exception
  and a message that says so, such as `Failed to download file`. A streamed download's event also
  times the block that the caller gives each chunk to, so its `duration` includes the caller's work,
  such as sending the file to a slow client, and one that raised is `Download of file interrupted`,
  as the exception may be the caller's, such as a client that disconnected.
- The cache store gets the logger `ActiveSupport::Cache::Store`, a
  `SemanticLogger::DebugAsTraceLogger`. Rails logs each cache operation through it, such as
  `Cache read: <key>`, which it logs at `:trace` rather than `:debug`, so that these lines appear
  only at `:trace`. The errors that a cache store swallows, such as a Redis or Memcached one, are
  now logged at `:error`.
- MongoDB: log each command of the MongoDB Ruby driver as one structured entry at `:debug`, through
  `Mongo::Logger.logger`, as it completes, in place of the driver's `MONGODB | ... | STARTED` and
  `SUCCEEDED` or `FAILED` text lines. The message is the command's name, such as `find`, or
  `find failed`, and the payload has the `database`, the `collection` (only for a command about a
  collection, such as `find`, `insert` or `getMore`), `command_name`, `command` (without the `$db`,
  `lsid`, `$clusterTime`, `txnNumber` and `signature` that the driver adds, and with each BSON
  number as its value and each BSON timestamp as its `t` and `i`), `server`, `command_request_id`
  (the driver's id of the command's message, not `request_id`, which a request's named tag holds as
  a String), `operation_id`, `connection_generation`, `connection_id` and `server_connection_id`,
  and for a failure, its message as `failure`; the entry's `duration` is in milliseconds. The
  command keeps its shape (its filter, sort, pipeline, projection and options), but the documents of
  an `insert`, the updates of an `update` and the deletes of a `delete` are logged as their number,
  `documents_count`, `updates_count` and `deletes_count`, and a binary value anywhere in it as its
  size, such as `<binary 262144 bytes>`. Rather than cutting the whole text at 250 characters as the
  driver does, while the client truncates its logs (`truncate_logs`, on by default) each String in
  the command is cut at 250 characters, and each Array at its first 100 items, with the number of
  items left out of its Arrays, when any, as `omitted_elements_count`, so that an Array keeps one
  type. The application's `config.filter_parameters` redact its keys. A sensitive command, such as
  an authentication, is logged without it, as the driver redacts it. Each client's own command log
  subscriber logs these entries, so the clients created before Rails initialized, which log through
  `Mongo::Logger.logger` too, are logged in the same way. A client given a logger of its own, with
  `logger:`, such as the one of Semantic Logger's MongoDB appender, keeps the driver's text in that
  logger, and has no structured entries. With Mongoid 8 or 9, whose railtie assigns `Mongoid.logger`
  to `Mongo::Logger.logger` once the application has initialized, the entries are logged under the
  name `Mongoid`. Needs `mongo` 2.15 or later (Mongoid 8 and 9 require 2.18): with an older driver,
  its text is left as it was. Off with `config.rails_semantic_logger.semantic = false`.
- Sidekiq: the `Completed #perform` entry of a job that raised has the exception that the job
  raised, rather than `Sidekiq::JobRetry::Handled`, which Sidekiq raises in its place when it will
  retry the job, so that its `exception.type` names the job's error. A job that Sidekiq skipped
  (`Sidekiq::JobRetry::Skip`) or stopped as it shut down (`Sidekiq::Shutdown`) did not fail, and
  Sidekiq reports neither to its error handlers: it is logged at `:info`, without an exception,
  rather than as an error. Before Sidekiq 7.3, which raises `Skip` in place of every job error that
  it will retry, a skipped job is still logged as an error, with the job's exception. An iterable
  job that Sidekiq interrupted and re-queued, such as at a deploy, or a job that Sidekiq stopped as
  it shut down, is `Interrupted #perform`, and a job skipped for any other reason
  `Skipped #perform`. Sidekiq's `Job raised exception` entry, which it logs after the job's logging
  context has ended, has the job's named tags again, such as its `jid`, and its payload no longer
  repeats the message as `context`.
- Sidekiq: log the exceptions that Sidekiq reports outside a job, at `:error`, such as those of its
  scheduled job poller and its processor, which it reports with no context, and of its lifecycle
  events, those that it reports about a job after it ran, such as from a `sidekiq_retries_exhausted`
  block or a death handler, and that of a job while `JobLogger.perform_messages` or
  `skip_default_job_logging` turns off the job logger's entries, or while Sidekiq runs another job
  logger. The error handler that replaces Sidekiq's logged none of them: it left out an exception
  with no context, and logged the others at `:info` without their exception, as if the job logger
  had already logged it.
- Sidekiq: the `Job raised exception` entry, and every other entry of the error handler, no longer
  logs the job's arguments: its `job` payload leaves out `args`, which hold an Active Job job's
  arguments even when the job sets `log_arguments = false`, and the raw job that Sidekiq could not
  parse (`jobstr`) is left out.
- Sidekiq: the entries about a job that Active Job runs, such as `Start #perform`, also have its
  Active Job `job_id` as a named tag, so that the Logs dashboard's job id filter finds them by
  either id.
- Sidekiq: the error handler names its logger after the job's class, or the class that Active Job
  wraps, as the job logger does, no longer its `display_class`, and leaves the `error_backtrace` of
  a previous failure out of the logged job.
- Active Job: `provider_job_id`, the id that the queue adapter gives a job, is logged as a String
  whatever the adapter, as Sidekiq gives it, where Solid Queue and Delayed Job give an Integer, so
  that the field holds one type in every entry.
- Solid Queue: each field holds one type in every entry, as a store that maps the fields of every
  entry to one type each, such as Elasticsearch, rejected the entries whose field had another.
  `job_id`, Solid Queue's own id of a job, is logged as a String, as Active Job's entries log their
  job id. The kind of execution of the jobs that it discards, such as `ready`, is `job_status` on
  `Discard job` and `Discard jobs`, and the exit status of a process that it replaces is
  `exit_status`, an Integer, rather than `status`, which a request's entries log as its HTTP
  status. A replaced process without an exit status, as one that a signal ended, has no
  `exit_status`, where it had the text `no exit status set`, and no `stopsig` or `termsig` when it
  has none.
- The default file appender no longer gives its formatter, color by default, to the file and IO
  appenders that the application added before Rails initialized, through
  `config.semantic_logger.add_appender`: each keeps the formatter it was given, such as `:json`.
- `add_server` and `add_console` give the default `:color` formatter only to a stream (`io:`, the
  default) or a file (`file_name:`). Any other destination keeps its own default formatter: a metric
  appender, which Semantic Logger v6 refuses a formatter for with an `ArgumentError`, an appender
  instance, which ignores it, and a logger (`logger:`) or an appender named by a Symbol (such as
  `appender: :syslog`), which no longer write colored text.

### Metrics

- Rails Semantic Logger records its metrics apart from its log entries, which no longer carry a
  `metric`: the metrics of each Rails component come from an `ActiveSupport::Notifications`
  subscriber of their own, whatever is logged, and reach a backend only once the application adds a
  metric appender, such as `appenders.add(metric: :otlp)`. They take OpenTelemetry's names where a
  convention exists, and otherwise names under the system that owns the event, such as
  `rails.action_controller.*`, with dimensions. Rails Semantic Logger's
  [Upgrading to v6](https://logger.reidmorrison.com/rails-upgrading.html#upgrading-to-v6) lists each
  metric that was renamed. Turn off every metric that Rails Semantic Logger records, those of
  Sidekiq, Delayed Job, Puma and MongoDB included, with the new option
  `config.rails_semantic_logger.metrics = false`, in `config/application.rb` or
  `config/environments/*.rb`.
- Each component's metrics are recorded through the component's own logger, the instance that its
  log entries use, such as `ActiveRecord::Base.logger` and `Sidekiq.logger`, whose name Semantic
  Logger 6.0 sends as the metrics' meter (the OTLP instrumentation scope): `Rack`,
  `ActionController::Base`, `ActionView::Base`, `ActiveRecord::Base`, `ActiveJob::Base`,
  `ActionMailer::Base`, `ActiveSupport::Cache::Store`, `ActiveStorage`, `ActionCable`, `Puma`,
  `SolidQueue`, `Sidekiq`, `Delayed::Worker`, and `Mongo` (or `Mongoid` with Mongoid 8 or 9).
  Controllers and jobs share their component's meter, and their class is a dimension. A logger's
  level silences only its log entries: its metrics are recorded at any level.
- Record `http.server.request.duration`, OpenTelemetry's stable metric for HTTP server requests: a
  histogram in seconds of the whole request, until its body is closed, with `http.request.method`,
  `url.scheme`, `http.route` (the route template without `(.:format)`, and none when no route served
  the request), `http.response.status_code`, and `error.type` (the status code of a 5xx, or the
  class of an exception that escapes). A new middleware, `RailsSemanticLogger::Rack::Metrics`, first
  in the middleware stack, records it. A request whose connection the application took over with a
  full hijack, such as a WebSocket or a long poll, is not recorded, whatever status it returned, as
  the server ignores it; a partial hijack is. A method that OpenTelemetry does not know is recorded
  as `_OTHER`: set `OTEL_INSTRUMENTATION_HTTP_KNOWN_METHODS` to a comma-separated, case-sensitive
  list of methods to replace the methods recorded by name, such as to record WebDAV's `PROPFIND`.
- Record `rack.request.queue.duration`, a histogram in seconds, without dimensions, of how long each
  request waited between the proxy and the application, such as for a free Puma thread. The same
  middleware reads when the proxy received the request from its `X-Request-Start` header, or else
  `X-Queue-Start`: the seconds, milliseconds, microseconds or nanoseconds since the epoch, with or
  without a `t=` before them, such as with NGINX's `proxy_set_header X-Request-Start "t=${msec}";`,
  or HAProxy's `http-request set-header X-Request-Start t=%[date(0,ms)]`, but not
  `t=%[date()]%[date_us()]`, whose microseconds have no leading zeros. A time up to a minute in the
  future, as from a proxy whose clock is a little ahead, is recorded as no wait; one that is
  invalid, further in the future, or over an hour old is ignored, and no header records nothing. The
  time that Puma waited for a slow client to send the body (`puma.request_body_wait`) is left out.
  The proxy must overwrite both headers, as a client can send them too.
- Action Controller: rename its metrics under `rails.action_controller`, since no OpenTelemetry
  convention covers them:
  - `rails.action_controller.process_action.duration` (was `rails.controller.process_action`), with
    `code.function.name` (`ArticlesController#index`), `http.response.status_code`, and `error.type`
    when the action raised. For the whole request, use `http.server.request.duration`.
  - Counters `rails.action_controller.halted_callbacks` (by `rails.action_controller.filter`),
    `rails.action_controller.rescued_exceptions` (Rails 8.1+, by `error.type`),
    `rails.action_controller.redirects` (by `http.response.status_code` and `code.function.name`),
    `rails.action_controller.unsafe_redirects` (Rails 8.1+, by
    `rails.action_controller.redirect.kind`, `open` or `path_relative`), and
    `rails.action_controller.csrf_events` (Rails 8.2+, by `rails.action_controller.csrf.reason`).
  - Histograms `rails.action_controller.send_file.duration`, `send_data.duration`, and
    `fragment_cache.duration` (by `rails.cache.operation.name`). `fragment_cache.duration` is
    recorded whether or not `config.action_controller.enable_fragment_cache_logging` is on, which
    now only decides whether its entries are logged.
- Action Controller: record how many queries each action sent to the database, as the histogram
  `rails.action_controller.process_action.queries` (`{query}`), by `code.function.name`, from the
  counts that Active Record adds to the action's payload: every query but schema and transaction
  statements, until the action returns, so not those of a body streamed after it, and without those
  served from the query cache. A high count for an action points to an N+1 query, across all of its
  requests.
- Action View: record `rails.action_view.render.duration` (was `rails.view.render.template`,
  `partial`, `layout`, and `collection`), a histogram in seconds by `rails.action_view.render.kind`
  and `rails.action_view.template`, the template's path from `app/views`. Every render is recorded,
  whether or not its `Rendered` entry is logged. A gem's or an engine's template is named by its
  path from its own `app/views`.
- Active Record: record `db.client.operation.duration`, OpenTelemetry's stable database client
  metric, a histogram in seconds of each query sent to the database, with `db.system.name`
  (`postgresql`, `mysql`, `sqlite`, ...), `db.namespace`, `db.query.summary`, and `error.type`. The
  summary is the name that Rails gives the query: `TRANSACTION`, or a model and an operation, such
  as `Article Load` or `Admin::User Update All`. A query with any other name, which an application
  can choose and could hold values that change or are sensitive, has no summary. Only the shape of
  the name is checked, so do not put changing values in names of that shape, such as
  `Tenant42 Load`. Rails names some of its own queries `SQL`, so they have none: before Rails 8.1,
  the one that loads the records of `eager_load`, and on any version, the one that first finds their
  ids, as when there is also a limit on a collection association. Queries served from the query
  cache, and `SCHEMA` and `EXPLAIN` queries, are left out. Active Record had no metric before.
- MongoDB: record `db.client.operation.duration`, as for Active Record, a histogram in seconds of
  each command of the MongoDB Ruby driver, with `db.system.name` (`mongodb`), `db.namespace` (the
  database), `db.operation.name` and `db.query.summary` (both the command's name, such as `find`,
  and never the collection), and `error.type` for a failure: the name of the server's error code,
  such as `Unauthorized`, else its number, or `_OTHER` when the server never replied. Its meter is
  `Mongo`, or `Mongoid` with Mongoid 8 or 9. Every client's commands are recorded, those of a client
  given a logger of its own included, from the clients created once Rails starts to initialize.
- Active Record: report the state of its connection pools each time the metrics are collected, with
  OpenTelemetry's up-down counters: `db.client.connection.count`, the open connections by
  `db.client.connection.state` (`used` or `idle`), `db.client.connection.limit`, and
  `db.client.connection.pending_requests`, the threads waiting for a connection. Each has
  `db.client.connection.pool.name`, the name of the database configuration, such as `primary`, and
  pools of the same name are added together. A dead connection, which a thread checked out and never
  returned before it ended, counts as `used` until Rails reclaims it. On Rails 8.1 and later, a pool
  without a limit has no `db.client.connection.limit`. Each process reports its own pools.
- Active Record: record `rails.active_record.transaction.duration`, a histogram in seconds of each
  transaction that reached the database, by `rails.active_record.transaction.outcome` (`commit`,
  `rollback`, `restart` or `incomplete`), `db.system.name` and `db.namespace` (from Active Record's
  `transaction.active_record` event).
- Active Record: count each strict loading violation that Active Record reports instead of raising,
  as `rails.active_record.strict_loading_violations` (`{violation}`), by `rails.active_record.model`
  and `rails.active_record.association`.
- Active Job: record its metrics under new names (was `rails.job.<event>`). The names that
  OpenTelemetry does not define are under `rails.active_job`, as those of every other Rails
  component are under `rails.<component>`, never under OpenTelemetry's `messaging`, and a job that
  Active Job runs on Sidekiq is recorded under both systems, `active_job` and `sidekiq`. Enqueuing
  and performing follow OpenTelemetry's messaging conventions, with `messaging.system.name`
  `active_job`, `messaging.destination.name` (the queue) and `rails.active_job.job.class`:
  - `messaging.client.sent.messages`, a counter of the attempts to enqueue a job, by
    `messaging.operation.name` (`enqueue`, `enqueue_at`, `enqueue_all`), and `error.type` when the
    attempt failed: a successful one has none. A job that a callback halted or skipped is not
    counted, as it was never sent, but one whose callback raised before it was sent is counted as
    failed, as Rails does not tell it apart. One whose callback raised once it was sent is counted
    as sent. Before Rails 8.1, a job deferred until its transaction commits is counted as sent when
    it is deferred, even if the transaction rolls back, and a skipped job that failed to be enqueued
    before is counted as failed, as it keeps that error. For `enqueue_all`, a failed job has the
    class of its `enqueue_error`, else of the exception that `enqueue_all` raised, else `failed`.
    When it raises, every job that is not marked as enqueued is counted as failed, including any
    that the adapter had yet to try or sent unmarked. When an adapter such as Sidekiq's enqueued
    only some jobs without saying which, the enqueued and the failed ones are counted by their queue
    and class if all share them, else by the system and the operation alone.
  - `messaging.client.operation.duration`, how long enqueuing took, by `messaging.operation.name`,
    `messaging.operation.type` (`send`), `rails.active_job.adapter.name`, and `error.type` (the
    class of the exception that enqueuing raised, or `aborted` when a callback halted the enqueue;
    for `enqueue_all`, the exception it raised, `failed` when no job was enqueued, and `partial`
    when only some were). For `enqueue_all` it has no queue or job class.
  - `messaging.process.duration`, how long the job ran, with `error.type` when it raised (`aborted`
    when a callback halted it).
  - `rails.active_job.queue.duration`, how long a job taken from its queue waited, from when it was
    due until it started.
  - Counters `rails.active_job.retries` (the retries of a job that raised, not a continuation that
    Active Job enqueues again after an interruption), `rails.active_job.exhausted_retries`,
    `rails.active_job.discards` (by `error.type`), `rails.active_job.interrupts` and
    `rails.active_job.resumes`, and the histogram `rails.active_job.step.duration` (by
    `rails.active_job.step.name`, `rails.active_job.step.interrupted`, and `error.type`).
    `rails.job.step_started` and `rails.job.step_skipped` have no replacement:
    `rails.active_job.step.duration` records each step as it ends.
- Action Mailer: record `rails.action_mailer.delivery.duration` (was `rails.mailer.deliver`), by
  `rails.action_mailer.mailer` and `error.type`, and `rails.action_mailer.process.duration`, how
  long building a mail took, by `code.function.name` (`UserMailer#welcome`) and `error.type`, both
  histograms in seconds, whatever is logged. A delivery skipped by `perform_deliveries = false` is
  not recorded.
- Record `rails.cache.operation.duration`, a histogram in seconds of each operation on an
  `ActiveSupport::Cache` store, by `rails.cache.operation.name` (`read`, `write`, `fetch_hit`,
  `generate`, `delete`, `exist`, ...), `rails.cache.store`, and `rails.cache.hit` for a read. The
  cache had no metric before.
- Active Storage: record `rails.active_storage.operation.duration`, a histogram in seconds of each
  operation of a storage service, by `rails.active_storage.operation.name` (`upload`, `download`,
  `streaming_download`, `download_chunk`, `delete`, `delete_prefixed`, `exist`, `url`,
  `update_metadata`, `mirror`), `rails.active_storage.service` (the kind of service, such as `Disk`,
  `S3`, `GCS`, `Mirror`, or `AzureStorage` on Rails 7.2, and the name of a custom service class
  without its `Service` suffix) and `error.type`, whatever is logged. A `streaming_download`'s
  duration and `error.type` include the block that the caller gives each chunk to, as Active Storage
  instruments the two together.
- Action Cable: record `rails.action_cable.perform_action.duration`, a histogram in seconds of each
  action that a channel performed, by `code.function.name` (`ChatChannel#speak`) and `error.type`,
  and count the messages broadcast as `rails.action_cable.broadcasts` (`{broadcast}`), by
  `error.type` only, as the names of broadcastings are not a fixed set. Action Cable had no metric
  before.
- Action Cable: count the subscriptions that channels confirmed and rejected as
  `rails.action_cable.subscriptions` (`{subscription}`), by `rails.action_cable.channel` (the
  channel class) and `rails.action_cable.subscription.status` (`confirmed` or `rejected`). Report
  the state of the process's Action Cable server each time the metrics are collected, as up-down
  counters: `rails.action_cable.connection.count`, its open WebSocket connections, and while it has
  any, its worker pool's `rails.action_cable.worker_pool.pending_tasks`, the work waiting for a
  thread, `rails.action_cable.worker_pool.thread.count` by
  `rails.action_cable.worker_pool.thread.state` (`busy` or `idle`), and
  `rails.action_cable.worker_pool.thread.limit`. Only once Action Cable has built its server, so an
  application that does not use it reports none.
- Sidekiq: record its metrics under OpenTelemetry names, with dimensions, whether or not the
  `Start #perform` and `Completed #perform` entries are logged:
  - `sidekiq.queue.duration` (was `sidekiq.queue.latency`): how long the job waited in its queue, a
    histogram in seconds, with `messaging.system.name` (`sidekiq`) and `messaging.destination.name`
    (the queue). It was the `metric_amount` of the `Start #perform` entry, which Semantic Logger v6
    would record as a counter. `enqueued_at` is read by its size, as seconds or milliseconds since
    the epoch, whether an Integer or a Float (Sidekiq 7 writes seconds, Sidekiq 8 milliseconds), and
    a job whose `enqueued_at` is not a number records none.
  - `messaging.process.duration` (was `sidekiq.job.perform`): how long the job ran, a histogram in
    seconds, with the same dimensions plus `messaging.operation.name` (`process`),
    `sidekiq.job.class`, and `error.type`, the exception class, when the job raises. A job that
    Sidekiq skips (`Sidekiq::JobRetry::Skip`), such as an iterable job that Sidekiq interrupts and
    re-queues at a deploy, has no `error.type` from Sidekiq 7.3, as Sidekiq::Metrics does not count
    it as failed. Before 7.3, Sidekiq raises `Skip` in place of every job error that it will retry,
    so a skipped job keeps its `error.type`.
  - `RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = false` and Sidekiq's
    `skip_default_job_logging` (Sidekiq 7.3+) turn off only the log entries now, no longer the
    metrics.
- Sidekiq: with `config.rails_semantic_logger.sidekiq_queue_depth = true`, report how many jobs wait
  in each queue, as the gauge `sidekiq.queue.depth`, and how long the oldest of them has waited, as
  the gauge `sidekiq.queue.latency` in seconds, by `messaging.destination.name` (in 5.4
  `sidekiq.queue.latency` was each job's wait, now `sidekiq.queue.duration`). Off by default, as
  they read Redis each time the metrics are collected; each Sidekiq server process reads them, and
  only while a metric appender collects the metrics. They need `metrics` on, and Rails Semantic
  Logger to replace Sidekiq's logger (`replace_sidekiq_logger`).
- Delayed Job: record `messaging.process.duration`, how long each job ran, a histogram in seconds,
  with `messaging.system.name` (`delayed_job`), `messaging.destination.name` (the queue, when the
  job has one), `messaging.operation.name` (`process`), `delayed_job.job.class` and, when the job
  fails, `error.type`; and `delayed_job.queue.duration`, how long the job waited from when it was
  due (its `run_at`) until a worker started it. Both go through `Delayed::Worker.logger`, and are
  turned off with `config.rails_semantic_logger.metrics = false`. A job that Active Job runs on
  Delayed Job is recorded under both systems, `active_job` and `delayed_job`.
- Solid Queue: record `solid_queue.operation.duration` (was `rails.solid_queue.<event>`), a
  histogram in seconds of every operation Solid Queue instruments, by `solid_queue.operation.name`
  (`claim`, `start_process`, ...) and `error.type`, whatever level it is logged at. It, and
  `solid_queue.failed_claimed_jobs`, are recorded only while Rails Semantic Logger replaces Solid
  Queue's logger (`replace_solid_queue_logger`), as the Sidekiq job metrics are only while it
  replaces Sidekiq's.
- Solid Queue: count, as `solid_queue.failed_claimed_jobs`, the jobs that Solid Queue failed because
  the process that claimed them died or stopped, by `error.type`, such as
  `SolidQueue::Processes::ProcessPrunedError`, or `_OTHER` for an event without one. No Active Job
  metric counts them, as they never finished performing, and `solid_queue.operation.duration` counts
  the operation once, however many jobs it failed.
- Solid Queue: with `config.rails_semantic_logger.solid_queue_queue_depth = true`, report how many
  jobs are ready to run in each queue, as the gauge `solid_queue.queue.depth`, and how long the
  oldest of them has waited, as the gauge `solid_queue.queue.latency` in seconds, by
  `messaging.destination.name`. Off by default, as they read the database, with one query grouped by
  queue, each time the metrics are collected, and every 5 minutes the queue names of every job that
  Solid Queue keeps; only Solid Queue's supervisor reads them, and only while a metric appender
  collects the metrics. They need `metrics` on, and Rails Semantic Logger to replace Solid Queue's
  logger (`replace_solid_queue_logger`).
- A metric appender declared in `config.rails_semantic_logger.appenders` by name, such as
  `appenders.add(metric: :otlp)`, sends Semantic Logger's own metrics too (entries processed,
  dropped and queued), unless it says `internal_metrics: false`: next to the metrics of Rails, they
  are few, and show whether logging keeps up. One added with `SemanticLogger.add_appender`, or given
  as an instance, keeps Semantic Logger's default, off. One that `rails_semantic_logger:install`
  moves into the appenders block from a top-level `config.semantic_logger.add_appender` sends them
  too. A metric class of the application's own under `SemanticLogger::Metric` must accept
  `internal_metrics:`, as every one that includes `SemanticLogger::Metric::Snapshots` does.
- The Rails metrics declare their dimension keys with `SemanticLogger.safe_dimension_keys`, so that
  an application whose `config.filter_parameters` holds `:name` or `:type`, which match keys by
  substring, does not redact `messaging.destination.name` or `error.type`, which would merge every
  series of a metric into one.
- Each counter, up-down counter and gauge has a unit in OpenTelemetry's notation: `{redirect}`,
  `{callback}`, `{exception}`, `{event}`, `{message}`, `{retry}`, `{job}`, `{interrupt}`,
  `{resume}`, `{broadcast}`, `{subscription}`, `{violation}`, `{connection}`, `{request}`,
  `{thread}` and `{task}`, and `s` for the queue latency gauges. So does the histogram
  `rails.action_controller.process_action.queries` (`{query}`).
- Without a metric appender the Rails metrics do no work, not even building their dimensions: each
  recorder asks `collecting_metrics?` first. The metric subscribers are then also silenced (they
  answer `silenced?`), so that Active Support builds no event for them, and skips an event whose
  other listeners are all silenced too, such as a cache read.

### Added

- Add `rails generate rails_semantic_logger:observability`, which adds a local observability stack
  for development: an OpenTelemetry Collector, ClickHouse and Grafana (on port 3301) in
  `compose.observability.yml`, keeping the data for 72 hours, with Grafana's ClickHouse data source
  and seven dashboards provisioned. Rails: requests by status, their latency and server errors, the
  slowest routes and controller actions, the request queue time, Puma's threads (from Puma's
  plugin), the controller events (exceptions that `rescue_from` handled, halted callbacks, redirects
  and unsafe redirects), render latency and cache reads, mail (deliveries, their p95, the p95 of
  building each mailer action, and failed deliveries), Active Storage's operations and their errors,
  and Action Cable (its connections, the subscriptions confirmed and rejected by channel, and its
  worker pool). Database: the queries by summary, MongoDB's commands included, their time, p95 and
  errors, the actions with the most queries, strict loading violations, the connection pools, and
  transactions by outcome, their latency and the share rolled back. Jobs: Active Job's jobs
  performed, failed, enqueued, retried and discarded, their duration and queue time, Solid Queue's
  ready jobs and the oldest one's wait by queue and its own operations, and Active Job continuations
  (each step's p95, interrupts and resumes). Overview (entries, errors and entries lost, by level,
  exception and process), Logs, Metrics (every metric, by its dimensions), and Semantic Logger (its
  own logging pipeline). The Logs dashboard filters by level, logger, text, request, action, job
  (Active Job's, Sidekiq's or Delayed Job's class), job id, exception (an exception that
  `rescue_from` handled, and the causes in a stack trace, included) and trace, shows each entry's
  logger and duration as columns, and lets a viewer show any attribute as a column from its field
  selector. Each dashboard can show one process at a time, links its actions, queries, jobs, errors,
  levels, loggers, traces and processes to their log entries, and marks each new `service.version`
  that the application sends as a release, once for a rolling deploy. The data source names the
  OpenTelemetry schema of the log table, so a new logs query in the query builder starts filled in.
  The generator runs `rails_semantic_logger:install`, then adds the `:otlp` log appender and the
  `metric: :otlp` appender, which sends Semantic Logger's own metrics too, to the development
  appenders only (in a block of their own when `config/application.rb` always declares the
  appenders). It adds only the kinds, logs or metrics, that development does not already send to
  OTLP, and, with a warning, none that `config/application.rb` may send there in development, such
  as under a condition. It names the application in development, as `service.name`, unless it is
  named already, and adds a `semantic_logger:traffic` task that sends sample data. See
  [Rails Observability](https://logger.reidmorrison.com/rails-observability.html).
- `rails generate rails_semantic_logger:install`: in development, the appenders block that it writes
  points to `rails_semantic_logger:observability`, and in deployed environments it lists, commented
  out, readable text on standard output plus the logs and metrics over OTLP, next to JSON on
  standard output.
- Add a demo app in `demo/`, built with `rails new` and the observability generator, that runs in
  Docker Compose on port 3300 with sample traffic: requests to endpoints that are fast, slow,
  failing and full of N+1 queries, sent with an `X-Request-Start` header as a proxy sends it; jobs
  on Solid Queue, a continuable one included; mail delivered from jobs; files stored with Active
  Storage on its Disk service; controller events; a chat over Action Cable with Solid Cable; and
  Puma's plugin. It is the demo of Semantic Logger's
  [Observability](https://logger.reidmorrison.com/observability.html) guide. CI runs it end to end:
  it checks that log entries and metrics of known values arrive in ClickHouse as they were sent,
  percentiles included, that every dashboard panel returns data, for every process and for one that
  its process menu lists, that its links find what they open, and that the releases are marked.
- Delayed Job: log each job that a worker runs, and what the worker logs, as structured entries, in
  place of its text with every value in it. A job logs `Start #perform`, then `Completed #perform`
  with its `duration`, or at `:error` with the `exception` that it raised and its `attempts`, and
  `Failed permanently` when Delayed Job gives up on it. Every entry logged while the job runs, the
  job's own included, has the named tags `job_class`, `job_id` and `queue`, so that the Logs
  dashboard's job and job id filters find them. For a job that Active Job wraps, `job_class` is the
  Active Job class, `job_id` its Active Job id, which Active Job's own tags repeat, and
  `provider_job_id` the Delayed Job id. A Delayed Job id is tagged as a String, as Active Job's and
  Sidekiq's ids are. The worker's own messages lose their timestamp and worker name, which is in the
  payload as `worker`, and the summary of each batch is `Jobs processed`, with `processed_jobs` and
  `failed_jobs` in the payload and the batch's `duration`. A worker that is not quiet, as under
  `rake jobs:work`, adds the server appenders in place of printing to stdout; one made with
  `quiet: false` that never starts, such as one whose `work_off` a script calls, no longer prints to
  stdout, so a script that wants its output on the screen adds the server appenders. A failure hook
  that raises is logged as `Error when running failure callback`, and an error while reserving a job
  as `Error while reserving job`, each with its exception, rather than its message and its backtrace
  as text. It is a `Delayed::Plugin`, with a prepend on `Delayed::Worker` for the messages that no
  callback reaches. `config.rails_semantic_logger.replace_delayed_job_logger = false` leaves Delayed
  Job's logger and its text as Delayed Job has them, and records none of its job metrics, as
  `replace_sidekiq_logger` does for Sidekiq. Rails Semantic Logger 5.4 always replaced Delayed Job's
  logger.
- Puma: add a Puma plugin, `plugin :rails_semantic_logger` in `config/puma.rb`, which reports the
  state of Puma's thread pool each time the metrics are collected, as up-down counters:
  `puma.thread_pool.thread.count` by `puma.thread_pool.thread.state` (`busy` or `idle`; with Puma
  8's `max_io_threads` the busy threads can pass the limit), `puma.thread_pool.thread.limit`
  (`max_threads`), and `puma.thread_pool.pending_requests` (Puma's `backlog`). In cluster mode the
  master reports each worker's last reading, by `puma.worker.index`, when it preloads the
  application, Puma's default with more than one worker.
- Active Record: log slow queries where `:debug` is not logged, as in production, with
  `config.rails_semantic_logger.slow_query_duration = 500` (milliseconds): a query that takes at
  least that long is logged at `:warn`, or `config.rails_semantic_logger.slow_query_log_level`
  (`:info` and above), with its call site, whatever `verbose_query_logs` and `call_site_level` are.
  A query that is not slow looks for its call site only while `verbose_query_logs` is on, or
  `call_site_level` is `:debug` or below, as in development. Its entry carries the SQL and binds, as
  at `:debug`: the bind values are filtered by `config.filter_parameters`, but values written into
  the SQL itself are not. Off by default.

### Fixed

- `RailsSemanticLogger.add_server_appenders` adds the `add_server` appenders once per process, so
  that a process that is a server in more than one way, such as `rails server` with a call in
  `config.ru`, or that also starts a Delayed Job worker, no longer writes each entry twice. A server
  without a first-party hook, such as bare `puma`, calls it in `config.ru`, after it requires
  `config/environment`: every Rack server loads `config.ru`, in each of Puma's modes. Move a call
  from a Puma hook, `on_booted` (`after_booted` from Puma 7), which 5.4 recommended, to `config.ru`:
  Puma runs that hook only in its master, once its workers have started, so in cluster mode the
  workers never added the appenders. A process forked from one that added them inherits them. Once
  they have all been removed, such as by `SemanticLogger.clear_appenders!`, it adds them again.
- `rails generate rails_semantic_logger:install` reads only code: it takes no setting from a
  heredoc, a multi-line String or word list, `=begin`/`=end`, a trailing comment, or the text after
  `__END__`. It leaves in place, and reports, a setting that shares its line with another statement,
  rather than removing both, and an appender whose arguments read `__FILE__` or `__LINE__`. It
  removes the top-level calls on `config.logger` and `config.log_formatter`, such as
  `config.logger.level = :info`, with their assignments, rather than only the assignments, but keeps
  an assignment while a line left in place reads it. An environment that loads another one with
  `load`, `eval` or `instance_eval`, or by a path such as
  `Rails.root.join("config/environments/production")` or `"#{__dir__}/production.rb"`, gets no block
  of its own, as one that uses `require_relative "production"` does, and a `require` that only names
  another environment in its condition, such as
  `require "newrelic_rpm" if ENV["APP_ENV"] == "production"`, no longer counts as loading it. A file
  in `config/environments` that has no `.configure do` block and loads no environment, such as a
  shared helper, is left alone, rather than reported as an error. An environment's
  `config.colorize_logging = true` overrides a `false` in `config/application.rb`, so its log file
  stays in color. Each setting that it leaves in place is reported with what to do about it, and the
  removal of a `RAILS_LOG_TO_STDOUT` block with how to log to standard output.
- Solid Queue: write the last log entries and metrics of each Solid Queue process as it shuts down
  gracefully. From Solid Queue 1.7.2, Solid Queue ends the processes that it forks, and Puma's
  plugin the supervisor that it forks, with `exit!`, which skips Semantic Logger's flush at exit, so
  they were lost at every deploy or restart. It flushes as the flush at exit does, with
  `SemanticLogger.flush(exiting: true)`, so that an outage of a destination does not hold up the
  shutdown. A flush that fails, or its check of whether the process ends, is reported to Semantic
  Logger's internal logger rather than raised, so the process still ends with `exit!`, and keeps the
  exception of its shutdown. A process that Solid Queue terminates at once, such as after its
  `shutdown_timeout`, still loses them.
- Action View: attaching the log subscriber no longer detaches every listener to the
  `render_template` and `render_layout` events, such as an APM gem's, the application's own, and on
  Rails 8.1+ Rails' structured event subscriber: only the listeners that log "Rendering".
- A request with an HTTP method that Rails does not know, such as `DEBUG`, no longer gets a 500 from
  the Rack logger while the `Started` entry is logged (in development, or with `started` on): the
  entry logs the method as the client sent it, and Rails answers with its 405.
- The default log file, `config.paths["log"].first`, is given to Semantic Logger with each `%` of
  `config.root` doubled, through `RailsSemanticLogger.default_log_file_name(config)`, so that an
  application under a directory such as `my%20app` boots and logs to that file: Semantic Logger
  reads a `%` in a file name as a format directive. That includes a relative log path that leaves
  the root, such as `../../shared/log/production.log` in a release directory. A directive that the
  application set in its log path, such as `config.paths["log"] = "log/app-%p.log"`, still expands.
  The appenders block that `rails_semantic_logger:install` writes names its log file the same way.
- A setting that Rails Semantic Logger has already read, such as `semantic` or `metrics` set in
  `config/initializers`, or `started` once the application has booted, is ignored with its warning,
  and keeps the value it had, as is an appenders block run once the logger is initialized. The value
  was stored and partly applied: a late `semantic = false` kept this gem's Rack logger beside Rails'
  text log subscribers, and a late `add_server` replaced the default screen appender, while a late
  `add` was never created.
- Entries logged while the server iterates a response body, such as a streamed template,
  `send_stream`, or any lazy body, carry the request's tags (`config.log_tags`, such as
  `request_id`), which are removed when the server closes the body, or when the application raises,
  as Rails' own Rack logger does. They were removed as the application returned.
- `config.log_tags` set in `config/initializers` apply to the requests' entries, as they do to
  Rails' own Rack logger.
- The log directories are created by Semantic Logger's file appender, once a file name's directives
  are applied, rather than by Rails Semantic Logger from the file name as declared: a declared
  `file_name: "log/%Y/app.log"` gets `log/2026/`, not a directory named `%Y`, and a new one on each
  reopen that changes it.
- The log subscribers of Active Record, Action View, Action Mailer, Active Job, and Solid Queue are
  silenced below the level they log each event at, as Rails' own are, so that Active Support builds
  no event object for them below the log level, as it did for every SQL query and render. Each is
  silenced only when it would log nothing: a job that fails is still logged at `:error` when the log
  level is above `:info`, where Rails' own subscriber drops it. Action Controller's is not silenced,
  as it logs through each controller's own logger. Active Job also builds no payload, nor writes the
  job's arguments as JSON, for an entry that its logger's level leaves out.
- Sidekiq 7.0 to 7.1.4: the error handler no longer logs Sidekiq's configuration (`_config`), which
  the JSON formatter could not write, so that the whole entry was lost, and reads from it the job
  logger that Sidekiq runs. An exception that Sidekiq reports without a context, such as in its
  scheduled job poller, is logged as `Sidekiq raised exception`, rather than with no message.
- Bugsnag: what `config/initializers` set on Bugsnag's logger, such as its level, or another logger
  that they give Bugsnag, is kept: the engine gave Bugsnag a new logger once the application had
  initialized. When Bugsnag is listed after Rails Semantic Logger in the `Gemfile`, Bugsnag's logger
  was `Rails.logger` while `config/initializers` ran, so a level set on it changed `Rails.logger`'s.
- Solid Queue: its log subscriber logs through `SolidQueue.logger`, so that a level set on it
  applies to the subscriber's entries too. It logged through a logger of its own of the same name.
- Active Job: on Rails 8.2, where `ActiveJob::Logging` holds Active Job's logger, Rails Semantic
  Logger no longer defines a logger on it, so Active Job's entries are named `ActiveJob::Base`, as
  on earlier Rails versions, rather than `ActiveJob::Logging`.
- Rails 8.2: an exception raised while a template streams (`render stream: true`) is reported to
  Rails' error reporter, as Rails 8.2 does, so that error services that subscribe to `Rails.error`
  receive it, and is still logged as a fatal entry with the exception.
- Action Controller: `ActionController::Live#log_error`, which this gem replaces, is private again,
  so it is no longer an action of a controller that includes `ActionController::Live`.
- The Mongoid extension, which keeps Mongoid from setting the levels of the loggers, is applied when
  Mongoid is listed after Rails Semantic Logger in the `Gemfile` too.
- The `rails server`, Mongoid, Action Cable logger proxy and ActiveModelSerializers patches no
  longer print "method redefined" warnings under `ruby -w`.

## [5.4.0] - 2026-11-29

- Requires Semantic Logger v5, 5.3 or later (`~> 5.3`), and no longer allows v6. The two gems keep
  their major versions in step: Rails Semantic Logger v6 will support Semantic Logger v6.
- Add `bin/rails generate rails_semantic_logger:install`, which configures an existing application for
  Rails Semantic Logger and moves it off the deprecated appender options. It removes the logger
  settings that Rails Semantic Logger ignores (`config.logger`, `config.log_formatter`, the
  `RAILS_LOG_TO_STDOUT` block), converts `config.rails_semantic_logger.format`, `ap_options`,
  `filter`, `add_file_appender` and `console_logger`, and the appenders added with
  `config.semantic_logger.add_appender`, into appenders, and writes an explicit
  `config.rails_semantic_logger.appenders` block into each environment: the appenders that Rails
  Semantic Logger created, so nothing changes until the application edits them: the log file is
  `config.paths["log"].first`, under `Rails.root` wherever the process starts. Deployed
  environments also list, commented out, JSON on stdout for containers. It leaves alone an
  environment that already declares its appenders, or loads another environment's settings, and
  leaves unchanged, and reports, one whose appenders it cannot list: a deprecated option inside a
  condition or set to a computed value, an appender to the screen inside a condition,
  `config.paths["log"]` set in the environment's file or in one that loads it, or both the log file
  and the screen turned off. One change: an appender that the application added with a formatter of
  its own now keeps it, where the default log file replaced it with the log file's formatter.
- A log file declared in `config.rails_semantic_logger.appenders` has its directory created, as the
  default log file did, so that `appenders.add(file_name: "log/production.log")` works where the
  `log/` directory does not exist yet.
- The deprecation warnings of the appender options name the install generator, and are not emitted
  while `rails generate` runs.
- Sidekiq: log a job with no class through Sidekiq's logger. Inside `RailsSemanticLogger::Sidekiq`,
  `Sidekiq.logger` named this gem's module rather than Sidekiq, so the job logger raised
  `NoMethodError` for such a job.
- Solid Queue: log the events that Solid Queue logs and this gem's subscriber, which replaces
  Solid Queue's own, dropped: the Solid Queue 1.7+ batch events `finish_batch` (info),
  `sweep_stalled_batches` (debug) and `batch_progress_error` (error, with the exception), and the
  Solid Queue 1.5.1+ `fork_boot_timeout` (warn). A `finish_batch` or `fork_boot_timeout` whose block
  raised is logged at error with the exception. The info, warn and error entries add the metrics
  `rails.solid_queue.finish_batch`, `rails.solid_queue.batch_progress_error` and
  `rails.solid_queue.fork_boot_timeout`. The `fail_many_claimed` warning now carries the error that
  failed the jobs, and `release_blocked` the `failed` flag, as Solid Queue logs them.

## [5.3.0] - 2026-11-20

- Requires Semantic Logger 5.3 or later.
- Rails 8.2: detach Rails' own log subscribers from `ActiveSupport.event_reporter`. Rails 8.2 moves
  its framework log subscribers off `ActiveSupport::Notifications` and onto the event reporter, so
  they kept running next to the semantic subscribers and every request, query, render, mail and job
  was logged twice. Fixes #332, in #333. Thanks to [Raheel Khan](https://github.com/raheelkhan).
- Active Job: replace Rails' log subscriber even when Active Job has not loaded by
  `after_initialize`. With lazy loading (the default in development and test) the semantic
  subscriber was never attached, so jobs were logged only as Rails' text lines. Eager-loaded
  applications (the production default) were not affected. Fixed in #333.
- Rails 8.2: log CSRF failures. Rails 8.2 reports them as `csrf_request_blocked`,
  `csrf_javascript_blocked` and `csrf_token_fallback` events instead of calling `logger.warn`
  directly, and only its own text log subscriber logged those events, so detaching it silenced the
  warnings. They are now logged at `:warn`, as Rails does, with `controller`, `action` and
  `sec_fetch_site` in the payload, while `log_warning_on_csrf_failure` is on.
- Rails 8.2: stop loading `ActionView::Base` and `ActionDispatch::Response` while the application
  boots. Rails 8.2 logs a "was loaded before application initialization" warning for each when eager
  loading is off (development and test by default), and fails the boot when
  `config.action_on_early_load_hook = :raise`. The `ActionController::Live` patch, which loaded
  `ActionDispatch::Response`, is now applied once Action Controller loads, and the Action View
  subscriber looks up its logger on first use instead of when its file loads.
- Active Record: key SQL bind values that have no column name by their parameter position (`$1`,
  `$2`, ...), as Rails 8.2 now does in its own SQL logs. These are casted binds, plain values such
  as those passed to `connection.select_all(sql, name, binds)`. All of them were previously logged
  under a single `nil` key, so a query with several such binds logged `binds: {nil: ["foo", 2]}`
  instead of `binds: {"$1": "foo", "$2": 2}`. Applies to every supported Rails version.
  **Log output change:** the `nil` bind key is gone, so update any log query, dashboard or alert
  that matches `payload.binds.nil` to match the positional keys instead. Binds that name their
  column, including `[column, value]` pairs, are still keyed and filtered by that name.
- Rails 8.1+: log open redirects reported by `config.action_controller.action_on_open_redirect =
  :notify`, and path relative redirects reported by
  `config.action_controller.action_on_path_relative_redirect = :notify`. Rails' text log subscriber
  never logs the `open_redirect.action_controller` and `unsafe_redirect.action_controller` events
  (on Rails 8.2 only its structured event subscriber reports open redirects), so neither was
  logged. Both are now logged at `:warn` with the redirect's stack trace, cleaned of gem frames, as
  the backtrace: open redirects with `location`, `request_method` and `request_path` in the payload,
  under the logger of the controller handling the request, and path relative redirects with `url`.
  When cleaning would remove every frame, as for a redirect from an engine's controller, the
  backtrace keeps instead the frames from the first one in the file that defines the controller's
  action, or every frame when there is none, with gem paths shortened.
- Active Job: support `config.active_job.verbose_enqueue_logs`, which Rails turns on in
  development for new applications. When it is on, each enqueue entry has the application code
  that enqueued the job as `source` in its payload, such as
  `source: "app/controllers/orders_controller.rb:18:in 'OrdersController#create'"`, where Rails'
  own log adds a `↳` line. It was ignored on every Rails version. As Rails does, the source is the
  first frame of the call stack that the application's `Rails.backtrace_cleaner` keeps, and every
  info and error entry gets one when there is such a frame: a job performed inline, such as with
  `perform_now`, has the code that performed it, while the perform entries of a job performed by a
  worker have none, and its Continuation step entries (Rails 8.1+) have the job's line. A job
  enqueued after its transaction commits (`enqueue_after_transaction_commit`, Rails 8.1+) is
  logged at the commit, so its source is the code that opened the transaction, as in Rails' own
  log. To use another cleaner, assign
  `RailsSemanticLogger::ActiveJob::LogSubscriber.backtrace_cleaner`.
- Active Job: close the parentheses in the message of an `enqueue` or `enqueue_at` that failed
  with an error, which reads as Rails words it:
  `Failed enqueuing MyJob (Job ID: 1a2b) to Sidekiq(default): RuntimeError (boom)`.
  It ended `... to Sidekiq(default) (RuntimeError (boom)`, missing a closing
  parenthesis, since 4.13.0. **Log output change:** update any log query or alert that matches the
  old message.
- Active Record: support `config.active_record.verbose_query_logs`, which Rails turns on in
  development for new applications. When it is on, each query entry, and each strict loading
  violation, has the application code that caused it as `source` in its payload, such as
  `source: "app/models/user.rb:12:in 'User.recent'"`, where Rails' own log adds a `↳` line. It
  was ignored on every Rails version. As Rails does, the source is the first frame of the call
  stack that the application's `Rails.backtrace_cleaner` keeps. To use another cleaner, assign
  `RailsSemanticLogger::ActiveRecord::LogSubscriber.backtrace_cleaner`.
- Action Controller: clean the backtraces it logs with the application's `Rails.backtrace_cleaner`,
  as Rails 8.1 does for its own subscriber, on every supported Rails version. Application frames
  are logged relative to `Rails.root`, and the application's backtrace silencers apply. This covers
  the open and path relative redirect backtraces, and the `source` of a `Redirected to` entry when
  `ActionDispatch.verbose_redirect_logs` is on (Rails 8.1+). **Log output change:** that `source`
  was an absolute path, such as
  `/srv/app/app/controllers/articles_controller.rb:12:in 'ArticlesController#create'`, and is now
  `app/controllers/articles_controller.rb:12:in 'ArticlesController#create'`, as in Rails' own log.
  On Rails 7.2 to 8.1, Rails' cleaner also leaves out frames outside `app/`, `config/`, `lib/` and
  `test/`, as Rails' own log does, so code in other directories, such as `packs/` or a local engine
  in `engines/`, is no longer the `source`; add to `Rails.backtrace_cleaner` to change that. To use
  another cleaner, assign `RailsSemanticLogger::ActionController::LogSubscriber.backtrace_cleaner`.
- Action Controller: skip logging, as Rails does, when the controller has no logger and
  `ActionController::Base.logger` is nil, instead of raising `NoMethodError` from the subscriber.
- Action Controller: leave the request out of the `unpermitted_parameters` context, as Rails'
  structured event subscriber does. The request refers back to itself, so the `:json` formatter
  overflowed the stack and the `Unpermitted parameter` line was never written, and the appender
  thread walked the request's env while the request was still using it. Fixed in #338. Thanks to
  [Philippe Vaucher](https://github.com/Silex).
- CI also tests against Rails edge (rails/rails `main`). A failure there is reported but does not
  fail the build, and the default `rake` task still runs only the released Rails versions.
- Clean the backtraces of logged exceptions with `Rails.backtrace_cleaner` by default, as Rails' own
  log does. Sets Semantic Logger 5.3's `SemanticLogger.backtrace_cleaner`, so the text formatters
  (`:default`, `:color`, ...) and the `:json` formatter, including the appenders that send JSON
  (HTTP, TCP, UDP, Kafka, ...), write only the application's frames, relative to `Rails.root`. The
  silencers in `config/initializers/backtrace_silencers.rb` apply, and an exception with no
  application frames, such as one raised entirely within a gem, keeps its whole backtrace. This
  covers every exception logged through Semantic Logger: requests, Active Job and Sidekiq job
  failures, and the application's own `logger.error(exception)` calls. Error services, such as
  Sentry or Bugsnag, still receive the full backtrace. See
  [discussion #236](https://github.com/reidmorrison/rails_semantic_logger/discussions/236).
  **Log output change:** backtraces were logged in full, with absolute paths. To log full
  backtraces again, set the `BACKTRACE` environment variable as with the rest of Rails, opt out
  with `config.semantic_logger.backtrace_cleaner = nil` in `config/application.rb`, or opt out
  for one appender with `formatter: {json: {backtrace_cleaner: false}}`.
- Action Dispatch: log a routing error, and the other exceptions in
  `ActionDispatch::ExceptionWrapper.silent_exceptions` (`ActionController::RoutingError` and
  `ActionDispatch::Http::MimeNegotiation::InvalidType`), without its backtrace when none of its
  frames is the application's, as Rails' own log does. Every other exception is logged as before. A
  request for a missing route, such as `/apple-touch-icon.png`, is now one line, after the
  response's status, instead of dozens of middleware frames:
  `Rails -- 404 Not Found -- Exception: ActionController::RoutingError: No route matches [GET] "/apple-touch-icon.png"`.
  It is logged with Semantic Logger's `log_exception: :partial`, so the entry has the exception's
  class and message but not the exception: the `:json` formatter writes them in the `message`
  rather than as an `exception`, and Semantic Logger's own error service appenders, such as
  `sentry_ruby`, receive a message rather than an exception. The message also names each exception
  that caused it, which Rails lists as "Caused by", without their backtraces, such as the
  `Mime::Type::InvalidMimeType` behind an invalid `Accept` header. Rails renders the exception, and error
  services hooked into Rails report it, as before. With `BACKTRACE` set, or a routing error raised
  from application code, the exception is logged with its backtrace;
  `config.semantic_logger.backtrace_cleaner = nil` does not change this. To leave these out of the
  log altogether, set `config.action_dispatch.log_rescued_responses = false`.
  See [discussion #236](https://github.com/reidmorrison/rails_semantic_logger/discussions/236).
- Action Dispatch: log a `SyntaxError` raised while handling a request, such as one in a file that
  Rails loads on demand in development. It was logged as
  `ArgumentError: Invalid value for logger exception`, since Rails passes it wrapped in an
  `ActiveSupport::SyntaxErrorProxy`.
- Redact the application's `config.filter_parameters` from every log entry by default, not only
  from the request parameters that Rails filters itself. Sets Semantic Logger 5.3's
  `SemanticLogger.sensitive_keys` once the application has initialized, so the value of every key
  that the filters match is written as `"[FILTERED]"` in the payload, named tags, and context of
  every entry, at any depth, by every appender. Keys are matched as written and in snake_case, so
  an `X-Api-Key` header in a payload is redacted, as `x_api_key`. See
  [semantic_logger discussion #272](https://github.com/reidmorrison/semantic_logger/discussions/272).
  **Log output change:** the filters match any key that contains them, so Rails' default filters
  (`:passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc`)
  also redact keys such as `max_tokens`, `token_count`, `cache_key`, and `api_key_id`, every
  `email`, and the `concurrency_key` of Solid Queue's entries. To opt out, set
  `config.rails_semantic_logger.redact_filter_parameters = false`; assigning
  `SemanticLogger.sensitive_keys = nil` does not opt out, since it cannot be told apart from never
  assigning it. An application that assigns its own `SemanticLogger.sensitive_keys` keeps them.
  Limits:
  - Rails' default filters do not match `Authorization` or `Cookie`; add them, e.g.
    `config.filter_parameters += [:authorization, :cookie]`.
  - Active Job `arguments` and Action Mailer `args` are logged as JSON text, which is not redacted.
    For a job that takes a secret, leave its arguments out of the log with
    `self.log_arguments = false`.
  - Proc filters are not applied, since they change values rather than match keys.
  - A dotted filter, such as `"credit_card.code"`, only matches a key named that, not a `code` key
    nested in `credit_card`. That includes the `"model.attribute"` filters that Rails adds for
    Active Record encrypted attributes.
  - Entries logged before the application has initialized may not be redacted.
- Record where each entry was logged, with Semantic Logger 5.3's `SemanticLogger.call_site_level`:
  the file, line, and method of the code behind it. The text formatters write it after the thread,
  such as `[1234:puma 1 articles_controller.rb:15 ArticlesController#index]`, and the `:json`
  formatter as `file`, `line`, and `method`. Unlike `backtrace_level`, it reads only the frames up to
  that code, about a microsecond per entry. For the entries of Rails' events, Rails Semantic Logger
  reads the stack up to the first application frame, with the subscriber's backtrace cleaner, which
  costs more. When there is none, it reads up to where Rails took over from the application, or the
  whole stack, when Rails did not take over, or a `verbose_*_logs` option needs the entry's source.
  - On by default in development, at every level. **Log output change:** to turn it off, or choose
    another level, set `config.semantic_logger.call_site_level = nil` (or `:info`, ...) in
    `config/application.rb`, `config/environments/development.rb`, or an initializer.
  - In the Rails console it replaces `backtrace_level`, which captured a backtrace for every entry
    at the default level. Backtraces in the console are back to the `:error` default.
  - The entries for Rails' events record the application code behind them, not Active Support's
    frame: for a query, the code that ran it; for a redirect, `send_data`, `send_file`, unpermitted
    parameters, and fragment caching, the line in the action; for Processing, Completed, and CSRF
    warnings, the controller's action; for `rescue_from`, where the exception was raised; for a
    render, the code that called `render`, or the template that rendered a partial; for Active Job,
    the code that enqueued or performed the job, or else the job's `#perform`; for Action Mailer,
    the code that delivered the mail, or else the mailer's action; for an exception that a request
    raised, including in a live or streamed response, where the application raised it.
  - Application code that only wraps what Rails runs, such as an `around_action`, or a worker's
    middleware, is not taken for the code behind an entry that Rails logs once it has taken over.
    The search stops where Rails dispatches an action, and where Active Job performs a job from its
    queue, so a template that Rails renders once the action has returned records no call site, and
    a job that a worker performs records its `#perform`, as does a job performed by the inline or
    test adapter. An action, or `#perform`, that a class inherits is labelled with the class that
    defines it, and a compiled template's frame has no label, since Rails names its method with
    numbers that change on every boot. With `BACKTRACE` set, every frame is the application's, so
    the call site is the first frame outside Rails Semantic Logger.
  - Entries with no application code behind them record no call site: Rack's `Started`, a halted
    filter chain, Sidekiq's job start, completion, and error handler entries, and Solid Queue's.
- Active Record: decide whether to log a query's backtrace by its entry's level, `:debug`, as
  Semantic Logger does, rather than the logger's level. With the logger at `:trace` and
  `SemanticLogger.backtrace_level = :debug`, the backtrace started in Active Support rather than at
  the application code that ran the query.
- Sidekiq: log a queue latency (`sidekiq.queue.latency`) of zero, rather than a negative one, when the
  job was enqueued by a host whose clock is ahead of this one. Semantic Logger 5.3 deprecates a
  negative `metric_amount`.

## [5.2.0] - 2026-09-05

- Deprecations: the gem's deprecator is now registered as
  `Rails.application.deprecators[:rails_semantic_logger]`, so the application's own deprecation
  settings govern it: `config.active_support.report_deprecations = false`,
  `config.active_support.deprecation = :raise`, or silencing that one deprecator by name. Rails'
  `active_support.deprecation_behavior` initializer only reaches deprecators in that collection, and
  this one was never added to it, so nothing an application configured could reach the warnings.
  Note that an application still setting deprecated options will now see them raise under
  `config.active_support.deprecation = :raise`.
- Deprecations: the warnings for the deprecated appender options (`format`, `ap_options`, `filter`,
  `console_logger`, `add_file_appender`) are no longer emitted from the setter. Those options are
  documented to be set in `config/application.rb` or `config/environments/*.rb`, which Rails reads in
  `load_environment_config`, long before `active_support.deprecation_behavior` applies the settings
  above, so warning from the setter landed in a window that no application configuration could
  reach. The warnings are now recorded and emitted once Rails has applied that configuration. Each
  option is reported once per boot, attributed to the first place it was set; options set later
  (from `config/initializers/*`, or at runtime) still warn immediately at their call site. Fixes
  #328.
- ActionCable: resolve the `TaggedLoggerProxy` class at runtime instead of requiring it by path.
  Rails 8.2 moves it from `ActionCable::Connection::TaggedLoggerProxy` to
  `ActionCable::Server::TaggedLoggerProxy`, as part of the `ActionCable::Server::Socket` refactor,
  and leaves no back-compat alias, so the unconditional
  `require "action_cable/connection/tagged_logger_proxy"` raised `LoadError` during
  `after_initialize` and failed the app's boot on Rails edge. Fixes #326.
- Documentation: the Semantic Logger documentation site has moved from `logger.rocketjob.io` to
  `logger.reidmorrison.com`. The gem's `homepage` and `documentation_uri` metadata now point there,
  as do the links in the README.

## [5.1.0] - 2026-07-20

- Require `semantic_logger` v5.1 or greater, keeping the two gems in lock step.
- Boot: a log file that cannot be opened is now caught during boot. Semantic Logger v5.1 opens the
  file appender's log file when it is created, so a bad path or insufficient permissions raises from
  `SemanticLogger.add_appender` and the engine's fallback (log to STDERR at `:warn`) runs as
  intended. Previously the failure surfaced asynchronously on the appender thread and the app booted
  against a silently broken appender. As a side effect the log file is now created as soon as the
  appender is added, even if nothing has been logged yet, matching the standard Rails logger.
- Boot: the rescue no longer reports a log file path problem when the failure came from the
  appenders block, where no path is involved. It now emits an accurate message per branch.
- ActionCable: fix an `ArgumentError` from `TaggedLoggerProxy` when the wrapped logger is a plain
  Ruby `Logger`, which accepts only a single progname argument. The v4.9 change always forwarded the
  full `(message, payload, exception)` signature, breaking `ActionCable::Connection::TestCase` tests
  such as `have_rejected_connection`. The extra arguments are now only forwarded to a logger method
  that can accept them. Fixes #317.
- Sidekiq: officially support Sidekiq 7 and 8, and test both in CI (Sidekiq 7.x on the Rails 7.2
  appraisal, Sidekiq 8.x on the Rails 8.0 and 8.1 appraisals).
- Sidekiq: remove support for Sidekiq 4, 5, and 6. These versions predate the gem's Rails 7.2 /
  Ruby 3.2 floor and were untested; the `Sidekiq::Logging` / server middleware patches, the pre-6.5
  `job_logger` wiring, the Sidekiq 5 `Worker` fallback, and the pre-7.1.6 error-handler branches
  are gone.
- Sidekiq: honor Sidekiq 8's `logged_job_attributes` setting, so additional job attributes can be
  added to the logging context (defaults to `bid` and `tags`, matching Sidekiq).
- Sidekiq: honor Sidekiq 8's `skip_default_job_logging` setting as an alternative to
  `RailsSemanticLogger::Sidekiq::JobLogger.perform_messages = false` for suppressing the
  `Start #perform` / `Completed #perform` messages.
- Add a `changelog_uri` to the gem metadata, so RubyGems links to this file. Thanks to
  [Philip Hallstrom](https://github.com/phallstrom).
- Remove the vestigial `sprockets < 4.0` development pin, which resolved to sprockets 1.0.2 with no
  `sprockets-rails` and therefore provided no Rails integration.

## [5.0.0] - 2026-06-29

- Bump the major version to keep it in lock step with Semantic Logger v5, and require
  `semantic_logger >= 5.0`.
- Appenders: add a `config.rails_semantic_logger.appenders do |appenders| ... end` block to declare
  log destinations by context. The method names the context (when) and the args name the
  destination (where): `add` is always created at init, `add_server` applies when serving requests
  (defaults to `$stdout`), and `add_console` applies inside the Rails console (defaults to
  `$stderr`). This replaces the single default `log/<env>.log` file appender plus the
  `format`/`filter`/`ap_options` options.
- Appenders: deprecate the `format`, `ap_options`, `filter`, `console_logger`, and
  `add_file_appender` options in favor of the appenders block. They still work but warn via the
  deprecator and will be removed in v6.
- Forking: rely on Semantic Logger v5's automatic reopen-after-fork (the `Process._fork` /
  `Process.daemon` hook reopens appenders in the child, once per process). Remove the now-redundant
  manual reopen hooks for Passenger, Resque, Spring, and SolidQueue, the rack/rackup `daemonize_app`
  overrides, and the DelayedJob plugin. Apps that opt out with `SemanticLogger.reopen_on_fork =
  false` are responsible for reopening themselves.
- ActionMailer: match Rails' `subscribe_log_level` gating so the `deliver` and `process` events are
  only emitted when the logger is at debug level, and log `process` at debug to match upstream.
- ActionMailer: include the full encoded message (`mail`) in the `deliver` payload, mirroring Rails'
  debug-level mail dump.
- ActionMailer: remove dead code from the log subscriber (the inapplicable `log_arguments?` branch
  and an unreachable, self-recursive date-string branch).
- ActionView: add `gc_time` to the `render_template`, `render_partial`, and `render_collection`
  payloads, matching the GC timing Rails now reports.
- ActionView: emit a `Rendered layout` completion event (with `duration`, `allocations`, and
  `gc_time`) to mirror Rails' `render_layout` subscriber. The upstream ActionView log subscriber is
  identical across Rails 7.2 / 8.0 / 8.1, so no version-specific behavior is required.
- ActionView: log under the name `ActionView::Base` (via `ActionView::Base.logger`) instead of
  `ActionView`, for consistency with the `ActiveRecord::Base`, `ActiveJob::Base`,
  `ActionMailer::Base`, and `ActionController::Base` logger names.
- ActiveJob: add the `enqueue_retry`, `retry_stopped`, and `discard` events (present in Rails since
  before 7.2 but never reimplemented here, so they previously produced no output).
- ActiveJob: add the Rails 8.1 Continuation events (`interrupt`, `resume`, `step_skipped`,
  `step_started`, `step`). The handlers are defined unconditionally; on Rails < 8.1 those
  notifications are never emitted, so no version-specific behavior is required.
- ActiveJob: fall back to `job.enqueue_error` when no `exception_object` is present, matching Rails,
  so a failed enqueue is no longer logged as a success.
- ActiveJob: add the `aborted` branch to `perform`, logging a halted `before_perform` callback as an
  error to match upstream.
- ActiveJob: add `enqueued_at` and `scheduled_at` to the event payload (when applicable), plus
  `executions`/`wait` on retry events and `step_name`/`step_cursor` on Continuation step events.
- ActiveRecord: handle the `strict_loading_violation` event (previously dropped entirely when our
  subscriber replaced Rails'), emitting the violation message plus a structured payload (`owner`,
  `association`, and `class` for non-polymorphic reflections).
- ActiveRecord: add `lock_wait` to the `sql` payload for async queries, matching Rails.
- ActiveRecord: only set `cached` in the `sql` payload when the result was served from the query
  cache, instead of writing `cached: nil` on every query.
- ActiveRecord: filter sensitive bind values via Rails' own `ActiveRecord::Base.inspection_filter`
  (derived from `config.filter_parameters`), replacing the previous partial filter that only
  handled a single leading Regexp. The upstream subscriber is identical across Rails 7.2 / 8.0 /
  8.1, so no version-specific behavior is required.
- Warn when a logger setting is configured too late to take effect. Settings consumed while the
  logger is built (the appenders block, `filter`, `format`, `ap_options`, `add_file_appender`,
  `semantic`, `replace_sidekiq_logger`, `replace_solid_queue_logger`) now print a warning when
  changed from `config/initializers/*`, which Rails loads *after* the logger is initialized.
  Settings consumed at the end of initialization (`started`, `processing`, `rendered`,
  `quiet_assets`, `action_message_format`) warn when changed after the application has booted.
  Configure logging in `config/application.rb` or `config/environments/<env>.rb`. Addresses #245.
- ActionController: restore the `processing` option, which had stopped taking effect. The
  `Processing` message was hardcoded to `:debug`; it is now logged at `:info` again when
  `config.rails_semantic_logger.processing` is true, matching the `started` and `rendered` options.
- Remove the long-deprecated and unused `named_tags` option. Supply a Hash to `config.log_tags`
  instead.
- Metrics (prototype): emit a Semantic Logger `metric` alongside each log entry that is logged at
  `:info`, `:warn`, or `:error`, so durations and event counts can be sent to a metrics backend.
  Names follow `rails.<component>.<event>`, dropping the `action_`/`active_` prefix (e.g.
  `rails.controller.process_action`, `rails.view.render.template`, `rails.job.perform`,
  `rails.mailer.deliver`, `rails.solid_queue.start_process`). Debug-level entries (e.g.
  ActiveRecord `sql`) carry no metric. **These metric names are a prototype and subject to change in
  a future release.**

## [4.20.0] - 2026-04-10

- Add a toggle to prevent replacement of the Sidekiq logger (`replace_sidekiq_logger`).
- Add configuration to toggle off Sidekiq "perform" messages.
- Sidekiq: log the replacement error handler's context at `:info` instead of `:warn`, matching
  upstream Sidekiq's default handler and removing duplicate noise (the exception itself is already
  logged at `:error` by the Job Logger). Fixes #271.
- Handle binary strings in `EventFormatter#format`. Fixes #284.
- Fix `Started` log line under Rails 7.1, with backward compatibility back to Rails 7.2. Fixes #281.
- Fix #282. Thanks @navidemad.

## [4.19.0] - 2025-12-09

- Add support for Rails 8.1.
- Move the bypass of double-counted query time methods to Rails 8.0.3 to catch the known
  double-counting issues reported in that version. Resolves #273.
- Handle `ActiveRecord::RuntimeRegistry.sql_runtime` private API move, and return early when
  setting runtime on Rails > 8.1.
- Avoid crashing in API-only (no assets) mode.

## [4.18.0] - 2025-07-25

- Respect `action_dispatch.log_rescued_responses`.
- Auto-detect SolidQueue and add `SolidQueue.on_start` support.
- Change how Rack requests are instrumented, and unsubscribe all listeners on Rails >= 7.1.
- Include `async: true` on async queries, with a workaround for a Rails 8 async query test issue.
- Fix the Rails version check in the ActiveRecord log subscriber.
- Allow customizing the message of an action log (`action_message_format`).
- Ensure filter params are still checked when cast to a regex, and are not revealed in SQL.
- Add missing conditionals to `ActionDispatch::DebugExceptions#log_error`.
- Replace Awesome Print with Amazing Print.
- Add CI against Rails 8.0.

## [4.17.0] - 2024-07-05

- Fix Sidekiq cross-version issues; add support for Sidekiq 7.2, 7.1.6, and 7.3.0.
- Initialize the Sidekiq 6 error handler, and only replace the default Sidekiq error handler when present.
- Use Sidekiq configuration where possible to override Sidekiq logging.

## [4.16.0] - 2024-07-01

- Fix the Sidekiq error handler not taking effect; duplicate the fixes to the Sidekiq v4 patches.
- Refine the metrics that are generated.

## [4.15.0] - 2024-06-27

- Add tests and support for Sidekiq 7, with a unified Sidekiq patch file.
- Avoid false positives during Resque detection.
- Ensure the load order of the optional Rackup dependency.
- Test the `ActionDispatch::DebugExceptions` extension and fix a couple of deprecations.

## [4.14.0] - 2023-11-16

- Add a test matrix entry for Rails 7.1.1 covering the `ActiveSupport::LogSubscriber#silenced?` patch,
  and only enable the `silenced?` patch for 7.1.1.
- Fix Ruby 3.2.2 and Rails 6.1 compatibility in the test suite.
- Fix Rack server deprecation in Rack 3.

## [4.13.0] - 2023-11-08

- Add support for Rails 7.1.
- Fix `log_arguments` of the mailer not working properly.
- Handle a nil logger in `ActiveJob::Logging`.
- Extend `#enqueue` and `#enqueue_at` in the ActiveJob subscriber to handle errors and aborts.
- Remove the `undef :broadcast` override since `ActiveSupport::Logger` dropped it.

## [4.12.0] - 2023-03-26

- Add support for Sidekiq 7.x.
- Add Ruby 3.2 to the CI matrix.
- Do not process the ActionController payload if params is not a Hash.
- Use `finish_with_state` inside `RailsSemanticLogger::Rack::Logger`.
- Require Rails subscribers only if defined.
- Avoid 2.7+ syntax that breaks compatibility with earlier Ruby versions.

## [4.11.0] - 2022-11-09

- Add ActionMailer logging with formatted args, and log exceptions correctly.
- Fix rendering of bind values for Rails 7.
- Support Sidekiq < 7.
- Only undefine `Rails::Server#log_to_stdout` if it is defined.

## [4.10.0] - 2022-02-05

- Test with Ruby 3.1.
- Avoid a warning when attempting to add a second console appender.

## [4.9.0] - 2021-12-28

- Add Rails 7 appraisals.
- Prepare for Semantic Logger v5, including direct access to appenders.
- Make it configurable whether to add the stderr logger when running a Rails console, and do not
  auto-add the console logger when one already exists.
- Use the legacy `thread_safe` gem for older versions of active_model_serializers.
- Eliminate method redefinition and `:: in void context` warnings.

## [4.6.2] - 2021-12-27

- Add Ruby 2.7 with Rails 6.1 to the CI test suite.

## [4.6.1] - 2021-08-15

- Set the minimum Ruby version to 2.5.
- Fix the bind column name for Rails 6.1.4.
- Silence method redefinition warnings.

## [4.6.0] - 2021-06-17

- Reopen Semantic Logger when running Rails as a Rack daemon. Fixes #69.
- Also log to stderr when running in a Rails console. Fixes #83.
- Log the payload when an ActiveJob `perform` raises an exception.
- Do not use `nil` as a payload key.

## [4.5.1] - 2021-05-03

- Add missing caching information to logs.
- Fix notification payload params absence.
- Use `request.remote_ip`. Fixes #128.
- Take Rails' `relative_url_root` into account when filtering Rack asset requests.

## [4.5.0] - 2021-01-24

- Test with Ruby 3.
- Add allocations to the payload for controller, view, and ActiveRecord logs.
- Add an option to disable logging for any ActiveJob jobs with sensitive arguments.
- Handle a nil bound key. Fixes #121.

## [4.4.6] - 2020-12-04

- Omit request and response from output.

## [4.4.5] - 2020-11-21

- Add support for Rails 6.1.
- Switch to Amazing Print.
- Use the correct namespace. Fixes #108.

## [4.4.4] - 2020-04-05

- Swap the ActiveJob log subscriber safely.

## [4.4.3] - 2019-10-10

- Use `Sidekiq.logger` when `Sidekiq::Logging` is unavailable.
- Fix unsubscribing notifications in Rails 6.
- Check for the specific method existence for the Spring `after_fork`.

## [4.4.2] - 2019-07-12

- Fix Rails 6 SQL logging with query cache.

## [4.4.1] - 2019-04-03

- Add proper informative ActiveJob events subscription, skipping subscription for older Rails versions.
- Remove minitest-rails to support the Rails 6 beta.

## [4.4.0] - 2019-02-06

- Remove the fork workaround now that Semantic Logger v4.4 handles it.

## [4.3.4] - 2019-02-01

- Use a class with default values. Fixes #84.

## [4.3.3] - 2018-12-18

- Fix the scope for `ActiveRecord::Base`.

## [4.3.2] - 2018-11-11

- Add support for Rails 5.2 and Rails 3.2.
- Add support for Delayed Job, with a plugin that reopens the log file `after_fork`.
- Log the source line from which the SQL query was submitted.
- Inspect the file param to prevent `to_json` from logging the entire file.
- Remove Rails monkey-patching where feasible, and replace `Rails::Rack::Logger`.
- Move Rails patches to `after_initialize`. Fixes #50.
- Fall back to `ActionController::Base.logger` when the logger returns nil. Fixes #62, #49.
- Keep calling an unused method so that Devise will work. Fixes #46.
- Only disable Sprockets asset quieting when logging is semantic.
- Fix bind variable logging, including attributes with several values.
- Remove the Concurrent Ruby logger replacement.

## [4.1.3] - 2017-06-16

- Fix non-colorized log output. Fixes #41.
- Allow the filter to be set via configuration. #19.

## [4.1.2] - 2017-05-24

- Switch to Rails version constants to support Rails 5.0.3.
- Fix the log subscriber monkey patch for Rails 5.0.3.
- Use `config.log_tags` for named tags.

## [4.1.1] - 2017-05-10

- Make backward compatible with Rails 4.2. Fixes #38.

## [4.1.0] - 2017-05-09

- Honor `ActionController::Base.enable_fragment_cache_logging`.
- Support named tags in the Rails Rack logger.
- Fix `log_subscriber` `Hash#except`.

## [4.0.1] - 2017-04-13

- Use Appraisal to manage gemsets.
- Fix ActiveRecord logging in Rails 5.1.

## [4.0.0] - 2017-03-02

- Update for Semantic Logger v4 (changed payload).
- Give Rack its own logger.
- Quiet assets by adding a filter to the `Rails.logger`. Fixes #48.
- Replace the Mongo logger.
- Replace ActionCable `#tag`, not `#tag_logger`. Fixes #29.

## [3.4.1] - 2016-12-01

- Replace the Mongo logger and update tests.

## [3.4.0] - 2016-10-13

- Include `SemanticLogger::Loggable` in `ActiveModelSerializers::SerializableResource`.

## [3.3.1] - 2016-06-01

- Add support for ActiveModelSerializers.
- Strip params from the path since they are already in the payload.
- Fix missing info in Rails 5. Fixes #16.

## [3.3.0] - 2016-04-12

- Switch to a Rails Engine, with an initial framework for tests.
- Support Controller `append_info_to_payload`; switch from a whitelist to a blacklist approach.
- Add a config option to disable the default Rails log file
  (`config.rails_semantic_logger.add_file_appender`).
- Add Travis CI testing for Rails 3.2, 4.1, 4.2, and 5.0.

## [3.1.1] - 2016-03-02

- Correctly handle `config.colorize_logging == false`.
- Handle the Rails 5 Beta 3 rename of the ActiveJob `#tag` method to `#tag_logger`.

## [3.1.0] - 2016-02-27

- Patch Rails so that it logs semantic data, and add configuration options.
- Patch the ActiveRecord log subscriber.
- Patch the ActionCable formatter.
- Enable one-line logging by default in production.
- Fix `Action::Controller.log_error`.

## [3.0.1] - 2016-02-14

- Fix ActionCable logger replacement, which stores its logger inside an instance of a
  configuration class. Fixes #10.

## [3.0.0] - 2016-02-08

- Update to Semantic Logger v3.

## [1.8.0] - 2015-12-09

- Replace Rails instance loggers to support inheritance.

## [1.7.0] - 2015-10-25

- Add stdout logging when running a Rails server configured to log to stdout. Fixes #7.
- Replace the Sidetiq logger if present.

## [1.6.1] - 2014-06-26

- Set `config.semantic_logger` to `SemanticLogger`.
- Move documentation to GitHub Pages.

## [1.6.0] - 2014-06-17

- Add support for the Spring gem.

## [1.5.0] - 2014-03-07

- Completely remove the Rails logger initializer so that the `:trace` level works. Fixes #5.
- Add a Sidekiq logger and detect older Resque versions. Confirmed working with Rails 3 and Rails 4.
- Fix an issue where Rails 4 was bypassing Semantic Logger in the controllers.

## [1.4.0] - 2014-01-30

- Replace the Resque logger if Resque is loaded, with support for process forking via `after_fork`
  callbacks. Fixes #2.
- Add Syslog appender examples.

## [1.2.0] - 2013-09-23

- Initial release: move Rails dependencies out of Semantic Logger and into this gem.
- Add tagged logging and colorized logging.
- Document Rails 4 support.
