# Rails Semantic Logger demo

A Rails app that sends its logs and metrics to an OpenTelemetry Collector, ClickHouse and Grafana,
built from this checkout. It needs only Docker. It is the demo of
[Observability](https://logger.reidmorrison.com/observability.html). What each dashboard shows, and how
to add the same stack to your own application, is in
[Rails Observability](https://logger.reidmorrison.com/rails-observability.html).

```sh
docker compose -f demo/compose.yml up --build -d
open http://localhost:3301     # Grafana: the Rails, Database, Jobs, Overview, Logs, Metrics and Semantic Logger dashboards
open http://localhost:3300     # the app
```

The `traffic` service sends a steady mix of requests, and keeps a few chat clients connected to Action
Cable. For a burst, a burst of errors, to use up the database connections, or a burst of busy chat
clients:

```sh
docker compose -f demo/compose.yml run --rm traffic bin/rails demo:spike
docker compose -f demo/compose.yml run --rm traffic bin/rails demo:errors
docker compose -f demo/compose.yml run --rm traffic bin/rails demo:connections
docker compose -f demo/compose.yml run --rm traffic bin/rails demo:cable
```

The app's version is the time it started. Restart it to release a new version, which every dashboard
marks with a purple line:

```sh
docker compose -f demo/compose.yml restart app
```

ClickHouse answers SQL at http://localhost:8123/play (user `dev`, password `dev`). Stop the demo,
and delete its data, with `docker compose -f demo/compose.yml down --volumes`.

## How it is built

Nothing here is a maintained Rails app. `Dockerfile` runs `rails new` with `template.rb`, which adds
Rails Semantic Logger from this checkout, runs `rails generate rails_semantic_logger:observability`
as a user would, and adds the demo's endpoints, job and traffic tasks. `compose.yml` includes the
generator's own `compose.observability.yml`, so the demo runs exactly the stack, Collector config
and dashboards that the generator writes.

| Endpoint | Shape |
| --- | --- |
| `GET /orders` | Fast, cached list, with a nested payload |
| `GET /orders/:id` | A lookup; a 404 for a missing order |
| `GET /reports/:id` | Slow: a `measure_info` block with the `demo.report.duration` metric, then a `ReportJob` that is sometimes retried and sometimes fails |
| `GET /checkout` | One in ten raise, giving a 500; each of the others mails a receipt from a job, whose delivery fails one time in twenty, or always with `?mail=busy` |
| `GET /invoices` | N+1 queries, each reported as a strict loading violation |
| `GET /signup` | One in five or more uses an email that is taken, so its query fails, which it logs, giving a 409 |
| `GET /files` | Uploads a file with Active Storage, downloads it, checks that it exists and deletes it; one in ten first downloads a file that is not stored, which it logs, giving a 404 |
| `GET /account` | One in five is redirected to sign in by a `before_action`, which halts it; one in ten of the others raises an exception that `rescue_from` handles, giving a 423 |
| `GET /account/return?to=` | Redirects to `to`: a path of the app, another host, or a path relative URL, which Rails reports as unsafe redirects (a path relative one as open too) |
| `GET /imports` | Enqueues an `ImportJob`, which Active Job continues step by step: interrupted before its isolated last step, then resumed |
| `GET /totals` | Eight threads that each hold a connection, more than the pool has. Only `demo:connections` calls it |
| `/cable` | Action Cable, with Solid Cable in a database of its own, so that `ReportJob` broadcasts from its worker. `ChatChannel` rejects a subscription to any room but `lobby`, `orders` and `support`, and its `speak` action takes a moment, then broadcasts to the room. The traffic chats through `lib/tasks/demo_cable_client.rb`, a small WebSocket client: one client in five first asks for the `private` room |

A signup whose email is taken rolls its transaction back, for the Database dashboard's transactions.
`config/puma.rb` enables Rails Semantic Logger's Puma plugin, for the Rails dashboard's Puma row.

Every log entry of a request carries the `request_id` and `user_id` named tags, and the trace id of
the `traceparent` header that the traffic sends, so the Logs dashboard can follow one request or one
trace. The traffic also sends `X-Request-Start`, as a proxy would, for the request queue time. Click
an action, a query, an error, a job, a level or a process on the other dashboards to see its log
entries there.

## End-to-end test

CI's "Demo end to end" job starts the demo, sends traffic, restarts the app to release a second version,
then runs two checks:

* `check_values.rb` sends a few log entries and metrics of known values through Semantic Logger's
  OTLP appenders, as a service of its own, and fails unless ClickHouse holds exactly those values: the
  fields of each entry, its trace, a counter, and the percentiles of two histograms, with the
  dashboards' percentile query.
* `check_dashboards.rb` runs the query of every dashboard panel through Grafana, and fails when any
  returns an error or no rows. It also follows the links of each panel, trying each with up to 100
  of the panel's rows, and fails when none of the rows tried finds anything. And it fails when a
  dashboard's Releases annotation marks nothing, when its process menu lists no process, or when a
  panel has no rows for any process that it lists.

To run them locally against a running demo, first release a new version, as CI does, unless you
released one in the last 30 minutes (`SINCE`, which `check_dashboards.rb` reads), and wait until the
app serves again:

```sh
docker compose -f demo/compose.yml restart app
docker compose -f demo/compose.yml up --detach --wait app
bundle exec ruby demo/check_values.rb
ruby demo/check_dashboards.rb lib/generators/rails_semantic_logger/observability/templates/observability/grafana/dashboards demo
```
