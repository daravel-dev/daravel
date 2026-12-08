# Operations

Running Daravel under real traffic: how many isolates, how many database
connections, when to refuse work, what to watch and how to stop. The
mechanics are in [Deployment](deployment.md); this page is about the
numbers. Measure on your own hardware before settling on any of them
([Benchmarks](benchmarks.md) shows how).

## Isolates

`APP_ISOLATES=N` runs a supervisor and N worker isolates on one port. Each
worker has its own event loop, so a worker uses at most one core; one
isolate leaves the other cores idle.

- Start with one isolate per core (or vCPU) the server may use, and measure.
  `dartisan doctor` notes `APP_ISOLATES=1: you are using 1 of N cores`.
- On a container platform the number of cores is the container's CPU
  limit, not the host's: two vCPUs means `APP_ISOLATES=2`.
- More isolates than cores adds context switches, not throughput.
- Endpoints that allocate a lot per request (a thousand wide rows decoded
  and encoded as JSON) scale poorly across the isolates of one process:
  measured, four isolates gained almost nothing while four processes
  gained 2.6×, most likely because the isolates share one heap and its
  garbage collections pause them all.
  Paginate such endpoints, stream them a page at a time
  (`Response.streamJson`, [Responses](responses.md#streaming-a-large-json-array)),
  or run several server processes behind the
  proxy instead of more isolates: `APP_PROCESSES=N`
  ([Deployment](deployment.md#several-processes)); benchmark scenario 13
  measures it (`bench/README.md`). `dartisan doctor --production` suggests
  `APP_PROCESSES` (half the cores, with `APP_ISOLATES=2`) when one process
  runs four or more isolates, and with more than one worker it notes
  `DART_VM_OPTIONS=--new_gen_semi_max_size=128`, a larger new generation
  that shortened those requests a little (81–90 ms to 70–77 ms).
- Each isolate has its own memory, so state an application keeps in a
  static (a revoked-token list, a counter, a cached value) exists once per
  isolate. Keep it in a shared store before raising `APP_ISOLATES`:
  `RateLimiter` for limits and counters, `Cache.store('process')` for
  short-lived values on one machine, the `database` or Redis cache store
  for what must survive a restart or reach every server (the `process`
  store keeps `CACHE_PROCESS_MAX_ENTRIES` entries, 10 000 by default, and
  starts empty), and
  `Auth.jwtGuard().invalidate()` for JWTs. `dartisan lint` reports such
  statics (`no_mutable_static_in_app`).
- Process-wide state (rate limits, the `process` cache store, locks,
  metrics) goes through the coordinator in the supervisor isolate, so a
  limit such as `throttle:60,1` holds for the whole server, not per
  worker.
- The coordinator answers every worker from one event loop, so what a
  value costs to send matters. The VM shares a string between the
  isolates of a process but copies a map or list, serialized by the
  sender. Measured round trip to another isolate and back (Dart 3.13 AOT,
  `bench/bin/isolate_payload.dart`): a 888 KB document as a `Map` takes
  9 ms, as a JSON `String` 6 µs, as a `Uint8List` 0.9 ms and as a
  `TransferableTypedData` 0.25 ms. The `process` store therefore sends
  values as JSON strings and keeps them so in the coordinator; numbers
  cross as numbers, so `increment` works. Application code that sends
  its own messages between isolates (a custom coordinator service, a
  compute task) should do the same: a string for anything JSON can
  express, `TransferableTypedData` for large binary data, a map only for
  small arguments.

### Embedded workers and coordinator services

Packages (and applications) can add an isolate of their own beside the
HTTP server, as `serve --embed-queue` adds the queue worker, and a service
to the coordinator every worker reaches:

```dart
Application createApp() =>
    Application.configure(basePath: '.')
        .withEmbeddedWorker('indexer', (app, control) async {
          // Its own booted application; its CoordinatorChannel reaches the
          // server's coordinator.
          await for (final message in control.messages) {
            if (message == 'stop') break; // the server is shutting down
          }
          return 0;
        })
        .withCoordinatorService(SearchStatsService.new)
        .create();
```

`dartisan serve --embed-worker=indexer` (repeatable, or
`SERVER_EMBED_WORKERS=indexer`) starts it; a name nothing registered
stops the server at start with a configuration error. The isolate is
named `daravel-<name>` and gets the respawn, crash backoff and stop of the
queue worker. `EmbeddedWorkers.send(name, message)` reaches its
`control.messages`. A coordinator service is registered on whichever
coordinator the process has (the application's own with one isolate and in
tests, the supervisor's with several), so workers call it with
`App.make<CoordinatorChannel>().call(name, op, args)`; a
`WorkerAwareService` hears when a worker isolate exits, and
`dartisan coordinator:stats` lists it.

## Database connections

Every isolate opens its own pool of `DB_POOL_SIZE` connections (10 by
default, or `pool=` in `DB_URL`), so a deployment opens up to:

```text
instances × APP_PROCESSES × (APP_ISOLATES + embedded workers) × DB_POOL_SIZE
```

connections (the embedded queue worker and scheduler, `SERVER_EMBED_QUEUE`
/ `SERVER_EMBED_SCHEDULER`, are isolates with a pool of their own), plus
separate queue workers, the scheduler, migrations and any Laravel
application on the same database. Keep that under about 80% of the
server's `max_connections` (100 by default on PostgreSQL, 151 on MySQL and
MariaDB). `dartisan doctor` computes one instance's product for
PostgreSQL, MySQL and MariaDB, compares it with the server's
`max_connections` and warns above 80%.

When the product is too large, lower `DB_POOL_SIZE` first: a worker rarely
needs more connections than it has requests waiting on the database at
once. If you run many instances, put a connection pooler such as PgBouncer
between them and PostgreSQL.

SQLite is a file, not a server: it has no connection limit, and it is the
wrong choice for production with several isolates (see
[Database](database.md#sqlite-or-postgresql)).

## Load shedding

Without a limit an overloaded worker queues every request until all of them
time out together. Two per-worker limits refuse the excess with `503` and
`Retry-After: 1` instead ([Load shedding](deployment.md#load-shedding)):

- `HTTP_MAX_QUEUE_DELAY` (new projects set `200ms`) refuses while the
  worker's event loop runs that late. It is the limit that sees CPU-bound
  or SQLite work, which the in-flight limit cannot; set it to the queueing
  delay you are willing to add to a response, and measure.
- `HTTP_MAX_IN_FLIGHT` caps requests awaiting I/O at once; about 2–4×
  `DB_POOL_SIZE` for a worker doing database work.

A steady stream of refusals (`http_requests_shed_total`) means the server
needs more isolates or instances, not a higher limit.

## Behind a reverse proxy

The workers share the port, and the operating system hands each new
*connection* to one of them; requests on that connection stay with that
worker. A proxy that keeps a single long-lived connection to the server
therefore sends everything to one worker. Let the proxy keep a pool of
upstream connections, several per worker. With nginx:

```nginx
upstream daravel {
    server 127.0.0.1:8000;
    keepalive 64;
}

server {
    location / {
        proxy_pass http://daravel;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
}
```

`http_requests_in_flight{worker="..."}` shows whether the workers are
evenly loaded.

## What to watch

Enable `/metrics` (`METRICS_ENABLED=true`, with `METRICS_TOKEN` in
production) and scrape it with Prometheus. Under a supervisor the numbers
of every worker are merged.

| Metric | Watch for |
| :-- | :-- |
| `http_request_duration_seconds` | p99 per route (`histogram_quantile(0.99, ...)`): the latency users feel |
| `http_requests_shed_total{worker}` | any steady rate: the server is overloaded |
| `http_response_write_failures_total{worker}` | any steady rate: responses that could not be written whole (a stream that does not match its declared length, a source that fails), each logged as `Failed to write response` |
| `http_server_uncaught_errors_total{worker}` | anything above zero: an error nothing in the server caught, logged at `error` as `Uncaught error in the server's zone` with its stack trace (at most one line a second, which says how many more came since the last one); the server went on serving |
| `http_requests_in_flight{worker}` | one worker much busier than the others: connection distribution (see above) |
| `http_requests_total{status}` | the share of `5xx` |
| `process_resident_memory_bytes` | steady growth over hours or days |
| `log_lines_dropped_total` | any increase: stdout, stderr or the log file fell behind or failed (an undrained pipe, a full disk), so log lines were dropped rather than blocking a worker or filling its memory |
| `shadow_replays_dropped_total`, `shadow_replays_failed_total` | with `withUpstream` shadow replays: a steady rate of skipped replays (raise `UPSTREAM_SHADOW_MAX_CONCURRENCY` or lower the sample rate) or of replays Laravel did not answer |
| `coordinator_messages_total` | its rate (`rate(...[1m])`) climbing with traffic: every worker asks the coordinator, which answers on the supervisor's event loop |
| `coordinator_call_duration_seconds{service}` | p99 above about 2 ms: rate limits, process cache reads and locks wait for the coordinator |
| `coordinator_rejected_total`, `coordinator_in_flight_peak` against `coordinator_max_queue` | any refusal, or a peak near the limit |
| `coordinator_call_timeouts_total{service}` | any steady rate |
| `metrics_series_dropped_total{metric}` | anything above zero: a label of that metric takes unbounded values |
| `coordinator_queue_lag_seconds`, `coordinator_queue_lag_peak_seconds` | above about 25 ms: messages wait that long in the coordinator's event loop (synchronous services such as rate limits and locks included, which `coordinator_in_flight` does not count), and rate limits, which wait 50 ms, start to fail open |
| `coordinator_expired_total` | any steady rate: the coordinator dropped rate-limit attempts and lock acquisitions whose callers had already timed out, instead of counting or granting them for nobody |

Every metric keeps at most `METRICS_MAX_SERIES` label sets per worker
(10 000 by default, `0` for no limit). Updates for a new label set beyond
that are counted in the metric's `{overflow="true"}` series and in
`metrics_series_dropped_total`, so a label fed from user input (a path, a
user id) costs one series instead of one per value on every worker and on
the coordinator. The `method` label of the HTTP metrics is `GET`, `HEAD`,
`POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` or `other`, since a client can
send any token as a method. Under a supervisor each worker publishes its
numbers when they changed (and every 15 s regardless), and the series of
every worker are summed: give a gauge that is not a total a `worker`
label.

`dartisan coordinator:stats --url=http://127.0.0.1:8000/metrics` reads
these from a running server and says what to do: back the rate limiter
with the cache store (`CACHE_LIMITER=database`), keep hot process cache
keys in each worker for a moment (`CACHE_PROCESS_L1_TTL=1s`), or move
that state to Redis (`withRedis()`).

Database connections are best watched on the database side
(`pg_stat_activity` on PostgreSQL), against the formula above.

## Graceful shutdown

On `SIGTERM` (or `SIGINT`) the server stops accepting connections, `/up`
answers `503` so a load balancer stops sending traffic, open WebSockets are
closed with "going away" so clients reconnect elsewhere, and in-flight
requests finish within `SHUTDOWN_TIMEOUT` (30 s by default). Under a
supervisor every worker drains, and a worker still running two seconds
after that is killed.

Give the orchestrator's grace period more than `SHUTDOWN_TIMEOUT`: Cloud
Run kills a container 10 s after `SIGTERM`, so use `SHUTDOWN_TIMEOUT=8s`
there; with systemd, keep `TimeoutStopSec` above it.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan down --secret / up` | `dartisan down --secret / up` | `PreventRequestsDuringMaintenance` | Same storage/framework/down file; bypass cookie daravel_maintenance. |
| `Log::info($message, $context)` | `Log.info(message, context)` | `Log.info` |  |
| `Log::withContext([...])` | `Log.withContext({...})` | `Log.withContext` |  |
