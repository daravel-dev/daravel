# Operations

Running Daravel under real traffic: how many isolates, how many database
connections, when to refuse work, what to watch and how to stop. The
mechanics are in [Deployment](deployment.md); this page is about the
numbers. Measure on your own hardware before settling on any of them
([Benchmarks](benchmarks.md) shows how).

## Isolates

`APP_ISOLATES=N` runs a supervisor and N worker isolates on one port. Each
worker has its own event loop, so a worker uses at most one core; one
isolate leaves the other cores idle. Unset, `APP_ISOLATES` is
[`auto`](#app_isolatesauto): one isolate per usable processor, held to 1
where the configuration only works in one isolate.

- Start with one isolate per core (or vCPU) the server may use, and measure.
  `dartisan doctor` notes `APP_ISOLATES=1: you are using 1 of N cores`
  when you set 1 yourself.
- On a container platform the number of cores is the container's CPU
  limit, not the host's: two vCPUs means `APP_ISOLATES=2`. On Linux the
  defaults that depend on the processors (`HASH_CONCURRENCY`,
  `Concurrency.maxWorkers`, `REVERB_SERVER_ISOLATES`) and
  `dartisan doctor` go by that limit: the CPU quota of the cgroup, v2 or v1
  (`docker run --cpus`, a Kubernetes CPU limit, systemd's `CPUQuota=`) and
  the processors the process may run on (`--cpuset-cpus`, `taskset`). Part
  of a processor does not count: 1.5 is 1. `usableProcessors` is that
  number for your own code. Not seen are a quota that is set on the pod
  only and that the container cannot see, and a CPU request without a
  limit: set those values yourself there.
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
  `TransferableTypedData` 0.25 ms. The `process` store therefore sends a
  JSON-shaped value (maps and lists exactly as `jsonDecode` builds them,
  `Map<String, dynamic>` and `List<dynamic>`) as a JSON string and keeps
  it so in the coordinator; numbers cross as numbers, so `increment`
  works. A typed collection (`Map<String, int>`, `List<String>`) crosses
  as the object, copied, and is copied again on every read from another
  isolate: JSON would give it back as `Map<String, dynamic>`, and
  `Cache.get<Map<String, int>>` and `remember` would miss it. A
  fixed-length or unmodifiable `List<dynamic>` cannot be told from a
  growable one by its type and comes back growable. A tree that reaches
  one collection twice crosses as the object too (JSON would make two
  copies; so the two places stay one object), and so does one of more than
  1 048 576 values (`ProcessStore.jsonShapedValues`). Telling them apart is
  one walk that visits each value once, checks the runtime type of every
  map and list against an allowlist and stops at the first other one: for
  a 1 MB document about 7 ms against 13 ms to encode it (Dart 3.14 AOT),
  which a JSON-shaped value pays on every write. For a large
  value read often, build it as `Map<String, dynamic>` (or `toJson()` it)
  to keep the shared string. Application code that sends
  its own messages between isolates (a custom coordinator service, a
  compute task) should do the same: a string for anything JSON can
  express, `TransferableTypedData` for large binary data, a map only for
  small arguments.

### `APP_ISOLATES=auto`

`APP_ISOLATES=auto`, and an unset (or empty) `APP_ISOLATES`, lets the
server choose the number when it starts: one HTTP isolate for each usable
processor, shared by the processes of `APP_PROCESSES`, and held to

- 1 with SQLite (one isolate writes),
- 1 with state that several isolates would split: `QUEUE_CONNECTION=memory`
  (jobs), a `QUEUE_UNIQUE_LOCK_STORE` whose values or locks are kept in
  each isolate (unique-job and scheduler locks, the queue's signals), a
  `CACHE_STORE` or `CACHE_LIMITER` whose store keeps its state in each
  isolate (`memory`, `array`, or a store of `withCacheStore` whose scope is
  the isolate), `PENNANT_STORE=array` (features; the default with
  `APP_ENV=testing`), and what packages name with `withIsolateState`:
  `SESSION_DRIVER=array` and the `cache` driver on such a store
  (daravel_session: a login in one isolate would be unknown to the
  others), `MCP_SESSION_STORE=memory` and a stateful `router.mcp`
  endpoint whose `sessionStore` is such a store (daravel_mcp),
- the memory limit of the container (cgroup v2 or v1), or the memory of
  the machine when there is no limit, counting 256 MiB for each isolate (a
  rule of thumb, not a promise that they fit). On Linux only: on another
  system `auto` does not know the memory. What else runs on the machine
  is not counted: write a number when a database shares it,
- the isolates the Dart VM runs at a time (the flags of `DART_VM_OPTIONS`,
  such as `--new_gen_semi_max_size`, change it),
- 8, and the `MAX` of `auto:MAX`.

Each process still gets at least one HTTP isolate, even with more
processes than processors or little memory. Otherwise `auto` never
starts more than that (`auto:MAX` only lowers it): write a number to get
more. The server logs what it chose
and why, and says `(the default)` when `APP_ISOLATES` is unset;
`dartisan doctor` shows the same line for its environment and
`DART_VM_OPTIONS`, without the options given to `serve`:

```text
APP_ISOLATES=auto: 4 HTTP isolates (8 usable processors; held to 4 by 1 GiB of memory). Database pool: 10 each, 40 connections at most.
APP_ISOLATES=auto (the default): 1 HTTP isolate (CACHE_STORE=memory keeps its state in each isolate). Database pool: 10 each, 10 connections at most.
```

The default `CACHE_STORE` is `process`, which `dartisan new` writes too:
the isolates of a server share it, so `auto` is not held for it (see
[Cache](background.md#cache) for what changes against `memory`). A number
is the opt-out: `APP_ISOLATES=1` keeps one isolate, and any number runs
that many, with the warning or refusal the stores above give it.
`CACHE_STORE=memory` with `APP_ISOLATES=1` is the behaviour of 1.29.
`serve --isolates=N` wins over both, and `serve --watch` runs one isolate.
A console command reads an unset `APP_ISOLATES` as 1.

A store that only the booted application shows (one a provider registers,
or one of `withCacheStore` named like a built-in) is seen after boot. The
server, and `dartisan doctor`, then hold the number to 1 without booting
the application again, so its providers run once; what the boot sized for
the number chosen stays (the database pool, the hashing isolates, the
`APP_ISOLATES` that `env()` reads), and the line says so:
`(CACHE_STORE=local keeps its state in each isolate; seen once booted, so
the database pool and hashing were sized for 7)`. So is a default
connection that is SQLite only in the configuration (`withDatabaseConnection`
or `withConfig`): `(SQLite: one isolate writes; seen once booted, …)`,
where a number of isolates with SQLite in memory is still refused.

A package whose state is kept in each isolate, or in each process, says
so with `withIsolateState`, rather than the framework naming its
settings:

```dart
builder.withIsolateState(
  (query) {
    final store = query.env.maybeString('WIDGET_STORE');
    return [
      if (query.cacheStoreScope(store) case final scope?
          when scope != StateScope.cluster)
        (
          setting: 'WIDGET_STORE=$store',
          advice: 'WIDGET_STORE=$store keeps widgets in each ${scope.name}. '
              'Use database or redis.',
          scope: scope,
        ),
    ];
  },
  settings: const ['WIDGET_STORE'],
);
```

What it names with `scope: StateScope.isolate` holds `auto` to 1, and a
number of isolates logs its advice when the server starts; with
`APP_PROCESSES` above 1 the process that starts the others logs, once, the
advice of both scopes, as the processes then differ (`dartisan doctor`
notes the first and warns of the second). A check is a pure query: it may
be asked before boot from the environment (`query.app` is null), once
booted, several times or not at all, as the settings and the command
require, so it must not start or set up anything. One that throws holds
the server to one isolate, as if it named a setting of each isolate, and
the start line names it with what it threw:
`(withIsolateState check for WIDGET_STORE (threw …) keeps its state in each
isolate)`. `settings` are the variables the check answers for: the core
reads `SESSION_DRIVER`, `SESSION_STORE` and `MCP_SESSION_STORE` from the
environment itself while no check answers for them, so an older
daravel_session or daravel_mcp, which registers none, is held too (from
the environment only: upgrade them together with daravel).

Before an application relies on `auto` (any `APP_ISOLATES` above 1), check:

- The `ApplicationFactory` given to `serveWith` must be sendable to a
  worker isolate: a top-level or static function that captures nothing
  (no socket, `ReceivePort` or open file), or the workers fail to start.
- What `main` registers outside `createApp` (a dashboard's authorization
  callback, a static set before `serveWith`) exists in the main isolate
  only: register it inside `createApp`, which every isolate runs.
- A provider runs in every isolate: a timer or periodic task it starts runs
  once per isolate, and a singleton or static holds a value per isolate.
  Use the scheduler, an embedded worker or a coordinator service for what
  must run once.
- Limits are per isolate: `HTTP_MAX_IN_FLIGHT=40` admits 40 requests in each,
  280 with seven isolates; `DB_POOL_SIZE` is per isolate too (unset, `auto`
  shares about 40).

`auto` reads the environment only, after `.env` is expanded: `DB_*`,
`HASH_CONCURRENCY`, `SERVER_EMBED_*` and the options of `serve`,
`APP_PROCESSES`, the processors and memory of the container, and the VM
flags. A server with `auto` runs as one with the numbers of that line
written in its environment, with the same warnings. What your code does is
not seen: a `HashConfig` given with `withConfig` has to set
`serverIsolates` and `embeddedIsolates` from the environment itself, as
with a number (they are 1 and 0 otherwise), and a connection
of `withDatabaseConnection` that sets its own pool keeps it.

What it changes, measured on 8 processors:

- Work held by the server's processors gets faster: plain text 5.6×, large
  JSON 3×.
- Work held by the database does not: heavy PostgreSQL queries on 7
  isolates of 5 connections reached 65% of 4 isolates of 4. For fast
  queries that load the database, use `APP_ISOLATES=auto:4` with
  `DB_POOL_SIZE=4`. For queries that mostly wait (slow I/O, services reached
  through the database), set a larger `DB_POOL_SIZE` and count
  `max_connections` and rolling deploys ([Database
  connections](#database-connections)).
- With the default VM flags logins are not faster: password hashing runs
  in isolates of its own (`HASH_CONCURRENCY`), which use every processor
  with one HTTP isolate already. With several, each HTTP isolate gets 2
  hashing isolates where the processors and the VM allow it (on 2
  processors; on 4 and 8 the isolates the VM runs at a time leave 1 each).
  Logins kept pace on 2 and 4 processors (99–100% of one HTTP isolate) and
  reached 91% on 8, with 7 hashing isolates for 8 processors. `DART_VM_OPTIONS=--new_gen_semi_max_size=128`
  gives the VM room for more: 2 hashing isolates each and 106%, with 8 HTTP
isolates instead of 7, but
  an endpoint that allocates a lot went from 1.98 GB to 3.56 GB, which is
  why it is not the default.
- While logins keep every processor busy, other requests wait for one.
  During a flood of logins the p99 of `/up` went from about 4 ms with one
  HTTP isolate to about 7–8 ms with `auto` on 2 and 4 processors (on 8, about 5 ms
  either way; with the flag above, 10 ms).
- Memory grows with the isolates, which is why the memory of the
  container or the machine holds the number.
- State kept in each isolate is split between them. That is why `auto`
  holds to 1 with the `memory` cache store, a `CACHE_LIMITER` in
  memory, `PENNANT_STORE=array` or sessions in memory. With a number above
  1, a server warns when it
  starts and `dartisan doctor` notes it: a value cached in one isolate is
  not seen by another, two of them can hold the same `Cache.lock()`, and a
  rate limit counted in each lets a client make up to N times its limit. In one process, use `CACHE_STORE=process` and leave
  `CACHE_LIMITER` unset (the coordinator counts for every isolate); with
  several processes or machines, use the `database` or Redis store for
  both.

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
queue worker; the only message `serve` sends it is `stop`. A coordinator service is registered on whichever
coordinator the process has (the application's own with one isolate and in
tests, the supervisor's with several), so workers call it with
`App.make<CoordinatorChannel>().call(name, op, args)`; a
`WorkerAwareService` hears when a worker isolate exits, and
`dartisan coordinator:stats` lists it.

A `Supervisor` built by hand closes its coordinator once its workers have
stopped. `ownsCoordinator: false` leaves that to whoever created it and
still needs it (`serveWith` closes it after the embedded workers), and
`onStopping` is called once when a stop begins (a signal, a crash loop, a
failed start or a caller).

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

With `APP_ISOLATES=auto` (or unset), an unset `DB_POOL_SIZE` is sized for those
isolates (unless the default connection is SQLite): about 40 connections
shared by every isolate that holds a pool, 5 to 10 each, so more than 40
from 9 such isolates, which the start line and `dartisan doctor` say.
`DB_POOL_SIZE=auto` asks for that size with a number of isolates too. A
number in `DB_POOL_SIZE` always wins, and `pool=` in `DB_URL` wins over
it. Console commands read `auto` as 10, and so do the queue workers
Horizon starts in a single process; in a process of `APP_PROCESSES` they
take its numbers. Not counted are other named connections (each has a pool of
its own), separate queue workers and other servers.

When the product is too large, lower `DB_POOL_SIZE` first: a worker rarely
needs more connections than it has requests waiting on the database at
once. If you run many instances, put a connection pooler such as PgBouncer
between them and PostgreSQL. A deploy that starts the new version before the
old one stops counts twice.

A server that has none left refuses the connection (`too many clients
already`, `Too many connections`). A pool that has others goes on with these:
queries wait for one of them, for `DB_CONNECT_TIMEOUT` at most, as in a full
pool, the log says so once a minute, and the pool asks the server again after
a second. A pool that has none answers `503` with `Retry-After`
(`PoolExhaustedException`, whose message names the settings to change), and
`/up/ready` fails, so a new version gets no traffic until the old one has let
go of its connections. The application starts all the same, and needs no
restart afterwards.

SQLite is a file, not a server: it has no connection limit, and it is the
wrong choice for production with several isolates (see
[Database](database.md#sqlite-or-postgresql)).

### When a pool of 20 pays

In one case: one isolate, many requests that write at the same time, and a
database that waits for its disk at each commit while its cores have time left.
With more connections, more commits go to the disk together. We measured requests
that insert one row each, on the native engine and PostgreSQL 16 with
`synchronous_commit` on, `DB_POOL_SIZE=20` against `10`:

| Isolates | Connections in all | Cores of the database | 64 requests at once | 16 requests at once |
|---|---|---|---|---|
| 1 | 20 instead of 10 | 2 | 13 % more requests a second, 14 % less CPU in the application | 11 % more, 19 % less CPU |
| 1 | 20 instead of 10 | 6 | 12 % more, 10 % less CPU | as many, 5 % less CPU |
| 4 | 80 instead of 40 | 2 | 7 % fewer | as many |
| 4 | 80 instead of 40 | 6 | as many | as many |

Where no commit waits for a disk (`synchronous_commit` off, all data in memory),
one isolate gained 3 to 7 % at 64 requests and nothing at 16. Four isolates lost
7 to 9 % at 64, and on two cores the slowest 1 % took 11 ms instead of 5: there
the cores of the database are the limit, and more connections only give them more
to switch between.

An application that saves much on MySQL or MariaDB has more to gain. The same
request on MySQL 8.4 and MariaDB 11.8 with the settings they come with (but for
`innodb_use_native_aio=0`, which our machine needs), on a disk, two cores for the
database and 64 requests at once:

| Isolates | Connections in all | MySQL 8.4 | MariaDB 11.8 |
|---|---|---|---|
| 1 | 20 instead of 10 | 35 % more requests a second, 21 % less CPU in the application | 19 % more, 13 % less CPU |
| 4 | 80 instead of 40 | 14 % more | 7 % more |

The runs with four isolates lay 5 to 15 % apart, so read their row as "perhaps a
little". Two and three isolates were not measured. Neither were updates, deletes
or a mix of reads and writes.

A larger pool does not help where few requests write at once, where the cores of
the database are busy already, or where many isolates bring enough connections
together. For an application that mostly reads we have no figures. Everything here
was measured on one machine with one small table, and is no promise for yours.

So count the connections of all isolates together, and leave the number as it is
unless `db_pool_waiting` stays above zero while the cores of the database are
not busy. Then try 20 with your own load, and check `max_connections` first. A
database on the same machine is also reached with less work over its
[Unix socket](database.md#a-database-on-the-same-machine).

## Load shedding

Without a limit an overloaded worker queues every request until all of them
time out together. Two per-worker limits refuse the excess with `503` and
a `Retry-After` of 1 to 3 seconds instead ([Load shedding](deployment.md#load-shedding)):

- `HTTP_MAX_QUEUE_DELAY` (`500ms` in production unless set, `0` or `off`
  turns it off) refuses who would wait that long for the worker once a
  [burst](deployment.md#a-burst-and-a-storm) has become a storm, refuses
  while its queries keep waiting that long for a pooled database connection
  or get none at all, and when a line for a handler that keeps growing would
  keep the request waiting that long. It sees CPU-bound or SQLite work and a
  pool that is too small for the load, without tuning; set it to the
  queueing delay you are willing to add to a response, and measure.
- `HTTP_MAX_IN_FLIGHT` caps requests awaiting I/O at once; about 2–4×
  `DB_POOL_SIZE` for a worker doing database work.

`HTTP_MAX_CONCURRENCY` refuses nothing itself: one worker runs the handlers of at
most that many requests at once and the others wait their turn, which
keeps a worker with many connections fast. Unless you set it, each worker
sets the number itself, and only while its handlers queue for the connections
of a busy database; it no longer counts a handler that was given 100
connections, except toward its upper bound. `0` turns that off
([Handler concurrency](deployment.md#handler-concurrency)).

A steady stream of refusals (`http_requests_shed_total`) means the server
needs more isolates or instances, not a higher limit.

## Requests past their timeout

A request whose handler has not answered within `HTTP_REQUEST_TIMEOUT` (30 s,
or the route's own `timeout(...)`) gets a `503`. The answer frees its handler
turn, but Dart cannot stop a running handler: its work runs on to its end,
holds its database connection, and may still commit after the client was told
it failed. Its scope does end with the answer: a scoped service that the work
holds is disposed of, and asking for one after that throws a `StateError`.
`HTTP_CANCEL_ON_TIMEOUT=observe`, the default, changes nothing of that and makes
it visible:

- At the timeout, a `warning` with the request's id and route says what the
  work waits on: `GET /reports/{id} timed out after 30.0s and its work still
  runs: waiting on query [pgsql] for 29.4s`. It names the connection, host,
  lock or job, never the SQL or the URL.
- `http_request_timeouts_total{mode,waiting_on}` counts them.
- When the work ends after all, a second `warning` says how long after, and
  `http_request_overrun_seconds{mode}` records it.

| `waiting_on` | The work was in |
| :-- | :-- |
| `query` | a query, or its wait for a connection of the pool |
| `transaction` | `DB.transaction` with no query running: its body between two queries, its wait for a connection to begin on, or its commit |
| `http` | a request of the `Http` client, its retries included |
| `lock` | `Cache.lock(...).block`, before it had the lock |
| `after_commit` | a callback that runs after the commit |
| `sync_job` | a job of the `sync` queue |
| `handler` | none of these: a computation, a timer, the request's body, a Redis command |

Of several at once the one that says most is named: a transaction only when no
query runs in it. A steady `query` or `transaction` points at the database
(a missing index, a row lock), or at a pool that is too small; `http` at a
client timeout longer than the request's. A stream or a WebSocket that stays
open after its handler returned is not a request past its timeout.

Read the body before the slow work. The server lets go of a body that nothing
has read when it answers, so a handler that first asks for it after the timeout
gets a `StateError` that says so, and so does a `terminate()` of a middleware.
A body that was read before stays. The native engine reads one of up to
`HTTP_NATIVE_INLINE_BODY` with the request, and that one stays too.

`HTTP_CANCEL_ON_TIMEOUT=enforce` also cancels that work, so that it gives its
connection back and does not write after the client was told it failed:

| At the timeout the work is in | What happens to it |
| :-- | :-- |
| `DB.transaction`, no query running | it rolls back at once; what its body still tries throws `OperationCancelledException` |
| a query | PostgreSQL, MySQL and MariaDB stop it, its transaction rolls back, and the connection goes back to the pool. SQLite runs a statement in one go, so none is running at the timeout. A query of a logout (below) or of `CancellationToken.uncancellable` runs on, within `DB_QUERY_TIMEOUT` |
| a wait for a connection of the pool | nothing runs on the connection it gets later |
| a request of the `Http` client, or its wait before a retry | its connection is closed, and it is not tried again |
| `Cache.lock(...).block` | the wait ends, and the lock is not taken |
| a job of the `sync` queue | the job is cancelled and fails, without a retry |
| an after-commit callback | the callbacks run to their end: the transaction has committed |
| anything else | it runs on until its next query, lock or dispatch, which throws |

A call that a payment gateway or a queue driver of your own has begun is not
ended by the cancel, so give its client a timeout. The gateways of
`daravel_payments` have the one of the `Http` client (30 s).

A query is stopped with PostgreSQL's cancel request, or with `KILL QUERY` over
a second connection on MySQL and MariaDB, so those servers need room for one
more connection then. Behind a load balancer that second connection may reach
another server: the `KILL` is sent only on the server that runs the query. When
it cannot be sent, or the server does not answer within 5 s, the query's own
connection is closed, the pool opens another, and the server may run the
statement to its end. The query an MCP tool is in is not stopped: its
transaction rolls back when that query ends.

A handler that answers in time may leave work running that it does not wait
for. What that work starts after the answer has no limit of the request, but
an `Http` request it was already in keeps the time the request had. A query it
was already in runs on, up to the query timeout; with `DB_PGSQL_CLIENT=package`
it keeps the time the request had. Start such work in `request.defer`, a queued
job, or `CancellationToken.uncancellable`.

The second warning then comes only for work that ran on for a second or more.
The exception that ends a cancelled handler is not reported as an error, and
the global middleware, `terminate()` and `request.defer` callbacks run as for
any answer.

A project of `dartisan new` has `enforce` in its `.env`. For an older one
`dartisan doctor --production` notes that it is not set, which does not fail
the check.

What a handler wrote outside a transaction before the timeout stays. Before
you turn `enforce` on, let `observe` run for a day and look at the routes it
names: put a write of several steps in `DB.transaction`, and work that must
finish in a queued job. Check `request.cancellation.throwIfCancelled()` in a
long loop of your own, and wrap clean-up that needs a query in
`CancellationToken.uncancellable`. A commit that the database is already
carrying out still succeeds, so a `503` does not prove that nothing was
written.

A logout that has begun (`guard.logout()`, `session.invalidate()`,
`Auth.jwtGuard().invalidate()`, the `revoke` methods of a token guard) runs to
its end by itself. Its client gets the `503` all the same, and may log out
again. Call it outside `DB.transaction`: inside one, the cancel rolls it back or
stops it halfway.

## Near the memory limit

At the memory limit of its container (`docker run --memory`, a Kubernetes
limit, systemd's `MemoryMax=`) the kernel kills the process: every isolate
and every request in flight. The server reads its memory every five seconds
and, after five readings in a row from 80% of the limit on, logs one
warning that names the numbers. It can also restart before the kill, which
you turn on:

| Variable | Default | At |
| :-- | :-- | :-- |
| `SERVER_MEMORY_WARN_PERCENT` | `80` | One warning in the log; the next one only after the memory was five points below. `0` is off |
| `SERVER_MEMORY_RESTART_PERCENT` | `0` (off) | The server drains as on `SIGTERM` ([Graceful shutdown](#graceful-shutdown)) and exits with code 12, as `queue:work --memory` does. `90` is a good value |
| `SERVER_MEMORY_FAIL_READINESS` | `false` | From the warning on, `/up/ready` answers `503` (`/up` still `200`); needs both of the above |

What is counted is what the kernel cannot take back: the memory of the
cgroup without its page cache. A server that reads or writes many files
fills the cache up to the limit, and that harms nothing. This is less than
the working set that `kubectl top` shows, which counts recently used cache.
Dart lets garbage lie until its heap has grown enough, and does not know
the limit, so the number in a warning can hold garbage. Before a restart, and
before readiness fails, the server collects it, at most once a minute, and
reads again. That stops the isolates for a moment (about 200 ms for a heap of
500 MiB, longer for a larger one, after which load shedding may refuse
requests that waited), so it is not done for a warning alone.

**Turn the restart on when something starts the server again**: Kubernetes,
`restart: unless-stopped` or `on-failure`, systemd's `Restart=on-failure`.
Without that, a server that restarts for its memory stays down, which is
why it is off by default. With one instance, the time of a boot is without a
server, as after a kill, but the requests in flight are answered. There is no
restart, and readiness does not fail either:

- in the first five minutes after a start: a limit too small for the
  application would restart it for ever;
- while the server itself holds less than half of the memory: a restart
  would not free what another program in the container holds.

Each is logged once as `no restart`, with the reason. A server that goes from
the threshold to the limit in less than about 25 seconds, the time of five
readings, is still killed: leave room between the two.

**Fail readiness only with other instances** behind a load balancer that
checks `/up/ready`. On the only instance it turns a warning into an outage,
and when all instances fill at the same rate it takes all of them out at
once. It is rarely needed: the drain itself answers `503`, and
`SHUTDOWN_DRAIN_DELAY` gives the balancer the time to see it. An instance
that stays above the warning for about a minute with readiness failing
restarts, also below the restart threshold, since without requests its
memory need not move again. It answers `200` again when the memory is five
points below the warning.

With `APP_PROCESSES` the limit is that of all processes together. Their
supervisor watches it, and instead of ending the server it drains the process
that holds the most memory and starts it again, while the others serve; the
next one follows only once that one listens again and the memory is still too
high. When its boot hangs, it is stopped and tried again
([Deployment](deployment.md#several-processes)); the memory is watched on, but no
other process is taken away until it listens, which is logged once as
`no restart`. `SERVER_MEMORY_FAIL_READINESS` does nothing there. With `APP_ISOLATES`
the isolates share one heap, so the whole process restarts.

Without a limit of its own (a virtual machine, macOS, Windows) nothing is
read: other programs use the machine's memory too. On a server run by
systemd, set `MemoryMax=` to have one. `serveWith` (`bin/server.dart`,
`dartisan serve`) watches; an application that calls `serve()` itself does
not. A restart hides a leak and does not mend it: look at
`process_resident_memory_bytes` over days.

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
evenly loaded. Where `HTTP_MAX_CONCURRENCY` holds them at a limit, add
`http_requests_waiting`: workers at the same limit can have lines of
different length.

### Request ids and trace context

Every request has an id, `request.id`: 24 hex characters the server
makes. The kernel puts it in the log context of the request as
`request_id`, and `RequestIdMiddleware` sends it back as `x-request-id`.
An `X-Request-Id` header from a client is not read.

A proxy that makes ids of its own (nginx's `$request_id`, a load
balancer's) can hand its id over, so that its log lines and the
application's share one id. Set `REQUEST_ID_TRUST_HEADER` to the header
it sends the id in, and trust the proxy with `TrustProxiesMiddleware`:

```nginx
proxy_set_header X-Request-Id $request_id;
```

```env
REQUEST_ID_TRUST_HEADER=X-Request-Id
```

The id is taken only:

- from a peer that `TrustProxiesMiddleware` trusts (its `proxies`, or
  `trustAll`), the same check as for `X-Forwarded-*`. From any other peer
  the header is ignored, so a client cannot choose the id of its own log
  lines. The proxy must set the header itself, replacing what a client
  sent, as `proxy_set_header` does.
- when the header comes once, with 8 to 128 of `A-Za-z0-9._-`. nginx's 32
  hex characters and a UUID qualify. A value with a space, a comma (a
  list, from two proxies), a control character or any other character,
  or the header sent twice, leaves the server's id, and the value is not
  logged.

From then on the proxy's id is `request.id`: the `x-request-id` of the
response, the `request_id` of the request's log lines and of the access
log. `TrustProxiesMiddleware` replaces it, because the server makes its
id before any middleware runs and only that middleware knows which peers
are trusted; the test client, which does not go through the server, does
the same. Log lines written before `TrustProxiesMiddleware` runs carry
the server's id, so keep it the first global middleware. A `request_id`
the application put in the log context itself before that is kept.

A request with a valid W3C `traceparent` header
([Trace Context Level 1](https://www.w3.org/TR/trace-context-1/)) belongs
to a trace. `request.traceContext` holds it, and the log context of the
request gets three more keys, with OpenTelemetry's names:

| Key | Value |
| :-- | :-- |
| `trace_id` | The trace, from `traceparent`: 32 hex characters |
| `parent_span_id` | The caller's span, the `parent-id` of `traceparent`: 16 hex characters |
| `span_id` | This server's span of the request: 16 hex characters, new for every request |

`traceparent` is read strictly: version `00` with exactly its four
fields, or a later version read over its first 55 characters (`ff` is
refused); lowercase hex only; a trace id and a parent id that are not all
zeros; the header once. Anything else is ignored, and the request then
has no trace context: the server does not start a trace of its own. Of
the trace flags only the one version `00` defines is kept, sampled
(`traceFlags` is `0` or `1`, and `sampled`): the other bits are dropped,
so they are never passed on.

`tracestate` is read only next to a valid `traceparent`, its headers
combined in order, as `request.traceContext?.traceState`. Its keys are
read as [Level 2](https://www.w3.org/TR/trace-context-2/) has them, a
superset of Level 1's: a lowercase letter or a digit, then up to 255 of
`a-z0-9_-*/@`. It is kept only when it is a valid list of at most 32
members, and at most 512 characters, the length the specification asks
every vendor to propagate: that is Daravel's limit, not a rule of the
specification, and a longer list is dropped whole, not truncated. It is
never logged, since each tracing vendor writes what it likes in it.

`traceparent` is read from any caller, not only from a trusted proxy, as
the specification asks of a service in a trace. Its ids say which trace
a request belongs to and grant nothing, and only lowercase hex reaches a
log line, so the header cannot write anything else into one. A client
can still claim any trace id: read `trace_id` as a correlation hint, not
as proof of where a request came from. A proxy in front can remove the
header when clients must not join traces (nginx:
`proxy_set_header traceparent "";`).

Daravel does not yet send `traceparent` on outgoing `Http` calls or
carry it into queued jobs; that is left for a later change. Until then,
pass `request.traceContext` on by hand where it is needed.

## What to watch

Enable `/metrics` (`METRICS_ENABLED=true`, with `METRICS_TOKEN` in
production) and scrape it with Prometheus. Under a supervisor the numbers
of every worker are merged, and those of embedded workers (the queue
worker, the scheduler, `withEmbeddedWorker`) with them; since 1.37.0 also
when the server has one isolate.

| Metric | Watch for |
| :-- | :-- |
| `http_request_duration_seconds` | p99 per route (`histogram_quantile(0.99, ...)`): the latency users feel, without the wait for a handler turn (`http_requests_waiting`, where `HTTP_MAX_CONCURRENCY` limits a worker) |
| `http_requests_shed_total{worker}` | any steady rate: the server is overloaded |
| `http_responses_uncompressed_total{reason}` | a steady rate: `CompressResponseMiddleware` left bodies of 1 MiB or more uncompressed, so the server sends more bytes than usual, because no worker isolate came free in time (`wait`, `HTTP_COMPRESS_OFFLOAD_WAIT`) or `Concurrency.maxQueue` was reached (`queue_full`); see [Compression](responses.md#caching-and-compression) |
| `http_request_timeouts_total{mode,waiting_on}`, `http_request_overrun_seconds{mode}` | any steady rate: requests answered `503` at their timeout while their work ran on, by what it waited on, and how long it ran on; see [Requests past their timeout](#requests-past-their-timeout) |
| `http_client_breaker_state{service,state}`, `http_client_breaker_refused_total{service,reason}` | with `Http.breaker`: any steady rate of refused calls, because an external service keeps failing (`open`) or `maxConcurrent` were running (`full`). The state counts the worker isolates that do not call the service; a worker leaves `open` only when its next call tries the service, so on little traffic it stays there after the service is back; see [When a service is down](http-client.md#when-a-service-is-down) |
| `http_response_write_failures_total{worker}` | any steady rate: responses that could not be written whole (a stream that does not match its declared length, a source that fails, on `dart:io` a client disconnected after `HTTP_SEND_TIMEOUT`), each logged as `Failed to write response` |
| `http_server_uncaught_errors_total{worker}` | anything above zero: an error nothing in the server caught, logged at `error` as `Uncaught error in the server's zone` with its stack trace (at most one line a second, which says how many more came since the last one); the server went on serving. That includes an error of a timer or stream subscription that a provider started while the server booted the application; one while boot still runs fails the start instead, and an `OutOfMemoryError` or a `StackOverflowError` ends the worker |
| `http_requests_in_flight{worker}` | one worker much busier than the others: connection distribution (see above) |
| `http_requests_waiting{worker}` | a number that stays above zero: requests wait for a handler turn (`HTTP_MAX_CONCURRENCY`). Expected under load with a limit; the time they wait is in the access log's time, not in `http_request_duration_seconds`, and they are not in `http_requests_in_flight` |
| `http_handler_limit{worker}` | the limit each worker applies. With `HTTP_MAX_CONCURRENCY=auto` it is 65536 (or the upper bound you gave) while nothing is held back, and lower while handlers queue for the connections of a busy pool: near the size of that pool, plus the handlers that wait for something else. One that stays down means the database is at its limit, or the pool is too small |
| `http_requests_total{status}` | the share of `5xx` |
| `process_resident_memory_bytes` | steady growth over hours or days |
| `health_check_up{check,critical,worker}` | `0`: a check of `/up/ready` failed when it last ran. With `critical="false"` (Redis as a cache) the readiness stays `200`, so this is where it shows |
| `db_pool_waiting{connection,worker}`, `db_pool_wait_seconds{connection}` | a number that stays above zero, or a p99 wait that climbs: queries wait for one of the worker's `DB_POOL_SIZE` connections. Next to `db_pool_connections{state="in_use"}` near the pool's size, the pool is too small for the load or the database too slow; see [Database connections](#database-connections) before raising it |
| `db_pool_connections{connection,state,worker}` | `in_use` against `DB_POOL_SIZE`; `idle` (MySQL and MariaDB only: PostgreSQL's pool does not say how many it holds open) that stays high on every worker: a pool larger than it needs to be |
| `db_pool_reads_sent_again_total{connection}` | only where short reads share connections (the default with the native engine): these reads ran a second time. A jump means that PostgreSQL ended connections (a restart, a failover, `pg_terminate_backend`); a steady rate, that reads which are mostly short are slow now and then, or wait for locks, and were stopped for those behind them; see [Database](database.md#short-reads-that-share-a-connection) |
| `cache_operations_total{store,result}` | the share of misses (`rate(...{result="miss"}[5m]) / rate(...{result=~"hit\|miss"}[5m])`) climbing: keys expire too soon or are flushed, and the work behind them runs again |
| `db_statement_cache_misses_total{connection}` | on MySQL and MariaDB, a steady rate: a hot path uses more statements than a connection keeps (`DB_STATEMENT_CACHE_SIZE`); see [Database](database.md#prepared-statements-on-mysql-and-mariadb) before raising it |
| `log_lines_dropped_total` | any increase: stdout, stderr or the log file fell behind or failed (an undrained pipe, a full disk), so log lines were dropped rather than blocking a worker or filling its memory |
| `shadow_replays_dropped_total`, `shadow_replays_failed_total` | with `withUpstream` shadow replays: a steady rate of skipped replays (raise `UPSTREAM_SHADOW_MAX_CONCURRENCY` or lower the sample rate) or of replays Laravel did not answer |
| `coordinator_messages_total` | its rate (`rate(...[1m])`) climbing with traffic: every worker asks the coordinator, which answers on the supervisor's event loop |
| `coordinator_call_duration_seconds{service}` | p99 above about 2 ms: rate limits, process cache reads and locks wait for the coordinator |
| `coordinator_rejected_total`, `coordinator_in_flight_peak` against `coordinator_max_queue` | any refusal, or a peak near the limit |
| `coordinator_call_timeouts_total{service}` | any steady rate |
| `metrics_series_dropped_total{metric}` | anything above zero: a label of that metric takes unbounded values |
| `coordinator_queue_lag_seconds`, `coordinator_queue_lag_peak_seconds` | above about 25 ms: messages wait that long in the coordinator's event loop (synchronous services such as rate limits and locks included, which `coordinator_in_flight` does not count), and rate limits, which wait 50 ms, start to be counted per isolate |
| `coordinator_expired_total` | any steady rate: the coordinator dropped rate-limit attempts, lock acquisitions and reads and writes of the `process` cache whose callers had already timed out, instead of doing them for nobody |
| `coordinator_health{state}` | `lagging` or `saturated` for more than a moment: see [How much the coordinator carries](#how-much-the-coordinator-carries) |
| `coordinator_deferred`, `coordinator_shed_total{service}` | calls the coordinator holds back now (cache and presence calls while it is saturated, broadcasts, metrics publishes and worker reports while it lags), and calls refused while it is saturated |

Every metric keeps at most `METRICS_MAX_SERIES` label sets per worker
(10 000 by default, `0` for no limit). Updates for a new label set beyond
that are counted in the metric's `{overflow="true"}` series and in
`metrics_series_dropped_total`, so a label fed from user input (a path, a
user id) costs one series instead of one per value on every worker and on
the coordinator. The `method` label of the HTTP metrics is `GET`, `HEAD`,
`POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` or `other`, since a client can
send any token as a method. Under a supervisor each worker publishes its
numbers when they changed (and every 15 s regardless), as an embedded worker
does beside any server, and the series of all of them are summed: give a
gauge of your own that is not a total a `worker` label. Without one, a gauge
that every isolate sets to 100 shows 300 with one isolate and two embedded
workers, as it does with three workers. A histogram needs the same buckets
in every isolate: where they differ, those of one of them are shown, and
one that an isolate does not have may count too few. A worker that is
started again, embedded or under a supervisor, begins to count anew, and what
the last one had counted leaves the sum. Prometheus takes a sum that goes down
for a reset, so `rate()` and `increase()` can show a peak that is none at that
moment, or miss what was counted around it.

`dartisan coordinator:stats --url=http://127.0.0.1:8000/metrics` reads
these from a running server and says what to do: back the rate limiter
with the cache store (`CACHE_LIMITER=database`), keep hot process cache
keys in each worker for a moment (`CACHE_PROCESS_L1_TTL=1s`), or move
that state to Redis (`withRedis()`).

The pool series cover each worker's own pools: `db_pool_connections` and
`db_pool_waiting` carry the worker (`sum without (worker) (...)` is the
process, and what it holds of the server's `max_connections`), while
`db_pool_wait_seconds` and `cache_operations_total` are summed over the
workers. On PostgreSQL they count while `/metrics` is enabled, when every
query asks the pool for its connection itself to see the wait (a request
handler already does under `HTTP_MAX_CONCURRENCY=auto`). A statement
behaves the same either way: one that leaves a transaction open, such as
`DB.unprepared('BEGIN')`, fails with the pool's error and its connection
is closed, rolling the transaction back; use `DB.transaction`. MySQL and
MariaDB count them always. A pool not opened yet, and SQLite, which has
none, show no series. The connections every instance and every
other client opens are still best watched on the database side
(`pg_stat_activity` on PostgreSQL), against the formula above.

### How much the coordinator carries

One process has one coordinator, on the supervisor's event loop, and it
answers every isolate of the process one message at a time: the rate
limits it counts (`CACHE_LIMITER` unset), every read, write and lock of
the `process` cache store, the revoked token ids of `auth.jwt` kept there,
presence channels and broadcasts between isolates, and each worker's
metrics and reports. What it can answer is fixed by that one event loop,
not by the number of isolates: `APP_ISOLATES` multiplies the messages
that reach it, not its capacity, and `APP_ISOLATES=auto` starts more
isolates on a larger machine. With `CACHE_STORE=process` every cache call
of every isolate is one more message; moving the cache from `memory` to
`process` sends more through the coordinator.
Leases take most of the load of larger rate limits off it (a worker counts
a batch of attempts itself), and `CACHE_PROCESS_L1_TTL` the reads of hot
cache keys; small limits and writes still go to it one by one.

When it falls behind, it says so and serves the urgent calls first. It
measures its own event-loop lag every 100 ms
(`coordinator_queue_lag_seconds`): from `COORDINATOR_LAG_WARN_MS` (5 ms)
three times in a row it is `lagging`, and from `COORDINATOR_LAG_SHED_MS`
(50 ms), or with 10 000 calls held back, it is `saturated`
(`coordinator_health{state}`); the two settings apply to a server of
more than one isolate. Locks, rate limits, the revoked token ids and the
scrape of `/metrics` are answered at once in every state. Reads and
writes of the `process` cache and presence channels are held back while
it is saturated, and broadcasts, metrics publishes and worker reports
while it lags; `coordinator_deferred` counts the calls held back now, of
both kinds, and the 10 000 are their sum. While it is saturated those
broadcasts, publishes and reports are refused
(`coordinator_shed_total{service}`), and the workers, told of the state,
fail them at once instead of sending them
(`coordinator_short_circuit_total{service}`), so a long saturation shows
there more than in `coordinator_shed_total`. A rate-limit attempt, a lock
acquisition, or a read or write of the `process` cache whose caller has given
up is dropped (`coordinator_expired_total`). A rate-limit call the coordinator does not
answer within 50 ms is counted in the isolate that asked, with a
warning (`Rate limiter could not count an attempt`, at most one a
second); a limit that fails closed refuses it. `dartisan coordinator:stats`
shows the queue lag, the expired and rejected calls and the round trips
of each service for a running server, with advice; read
`coordinator_health`, `coordinator_deferred` and `coordinator_shed_total`
on `/metrics`.

A cache call that the coordinator refuses, because its queue is full, or
does not answer in time ends with an error that is a
`CacheUnreachableException`: the request gets a `503` with `Retry-After`.
`Cache.remember` and `Cache.flexible` compute the value instead, possibly
beside another caller, and store it if the coordinator answers by then. A plain `Cache.get` is an error rather than a miss, so that a
server with too much to do does not send every reader to the database.

So when the coordinator lags or is saturated for more than a moment, or
`coordinator_expired_total` and `coordinator_shed_total` grow steadily,
move the state off it rather than adding isolates: `CACHE_LIMITER` and
`CACHE_STORE` on Redis (or `database`), which every isolate and process
reaches on its own. Several processes (`APP_PROCESSES`) each have a
coordinator, but they need those stores anyway, as do
[several replicas](deployment.md#several-replicas).

### Asking a running server: `doctor --live`

`dartisan doctor --live` asks the server running on this machine to
diagnose itself and prints what it finds with what to do, one check per
line, as `doctor` does. It exits with 1 when a check fails. Each answer covers:

- memory: the process's RSS, against its memory limit (cgroup v2 or v1), when
  it has one;
- readiness: each check of `/up/ready`, its error included (a warning, not
  an error, for one that is not critical). For each error
  in the answer, the server takes the first line, redacts URLs and DSNs,
  then limits the result to 300 characters including the ellipsis;
- the default database connection: a `SELECT 1`, the time it waited for a
  pooled connection and the pool size;
- queues: the jobs waiting on the default queue of the default connection,
  and on the queues of `--queues=emails,reports` (20 at most);
- isolates: each worker's event loop lag (the longest it was held in the
  last minute or two), when it last reported, and its last errors (time,
  message and error type, one line each). URLs and DSNs in them are
  redacted, but other text is not: an error message that quotes a secret
  (a key, a token in a header it printed) shows it here. An answer that
  misses isolates, because the coordinator did not answer or because fewer
  isolates reported than the process runs, says so in a warning, and the
  command then ends with "the answer is incomplete" instead of "All checks
  passed";
- `/metrics`, read whether or not `METRICS_ENABLED` serves it: the
  coordinator advice of `coordinator:stats`, requests shed, log lines and
  label sets dropped, and a worker with three times the median of
  requests in flight. Only `METRICS_ENABLED=true` counts the HTTP
  requests. With `METRICS_ENABLED=false` and several isolates, the numbers
  are those of the isolate that answered only, as a warning says: the
  others publish theirs only when metrics are on.

Most rows of the table above map to one of these checks.

The endpoint is off unless `DOCTOR_LIVE_TOKEN` is set in the server's
environment. The token must be at least 32 characters (`openssl rand -hex
32`); a shorter one stops the boot. With it set, every isolate measures its
event loop lag and keeps its last 20 errors. `GET /_daravel/doctor` answers
only a request that comes straight from this machine:

- the socket's own address is a loopback address. The client address a
  trusted proxy reports is not read;
- its `Host` is a loopback name (`localhost`, `127.0.0.1`, `[::1]`). A
  request without a `Host`, or with an empty one, is not answered;
- it went through no proxy: no `Forwarded`, `X-Forwarded-*`, `X-Real-IP`,
  `CF-Connecting-IP` or similar header;
- `Authorization: Bearer <DOCTOR_LIVE_TOKEN>`, compared in constant time.

A request that fails one of the first three gets what a request for a path
nothing serves gets, token or not: the same 404, with any method, and no
`405` or `Allow`. A direct request from this machine with a wrong token
gets a 401. The endpoint is not a route: it answers ahead of routing and
of the other middleware, and does not show in `route:list`. A proxy on
the same machine also connects from a loopback address, so the token is
what keeps out a request the proxy forwards. The other checks make sure
that a leaked token alone is not enough from outside. Block the path at
that proxy all the same: `respond /_daravel/* 404` in a Caddyfile,
`location /_daravel/ { return 404; }` in nginx. Load shedding never
refuses, and `HTTP_MAX_CONCURRENCY` never holds back, a request that comes
straight from this machine as above, as with `/up`. Any other request for
the path is refused or held back as the others are, so an overloaded
server does not tell from outside whether the endpoint is on.

The command reads `DOCTOR_LIVE_TOKEN` and `APP_PORT` from the same `.env`
as the server. It asks every process of `APP_PROCESSES`, on its own port,
counted from `APP_PORT`, or after a [swap](deployment.md#swapping-to-a-new-release)
on the ports where the running server says it serves now
(`storage/framework/server-<port>.json`).
`--url=http://127.0.0.1:8001` and `--token=...` override them, and `--json`
prints the answers as they are, with the same exit code: 1 when a check
fails. A token with a line break, another control character or a
non-ASCII character is refused before anything is sent, and never
printed. Prefer `DOCTOR_LIVE_TOKEN` in the
environment to `--token`, which other users of the machine can see in the
process list. The command refuses a `--url` that is not on this machine,
and `localhost` unless every address it resolves to is a loopback one.
It then connects to those addresses, over https too, without looking the
name up again. It follows no redirect, so the token is never sent
elsewhere, and prints a URL without its user info or query. In a container, run it
inside: `docker compose exec app bin/dartisan doctor --live`.

## Graceful shutdown

On `SIGTERM` (or `SIGINT`) the server stops accepting connections, `/up`
answers `503` so a load balancer stops sending traffic, open WebSockets are
closed with "going away" so clients reconnect elsewhere, and in-flight
requests finish within `SHUTDOWN_TIMEOUT` (30 s by default). Under a
supervisor every worker drains, and a worker still running two seconds
after that is killed.

The HTTP server stops when the last request in flight has been answered,
and the process ends once the embedded workers (below) have stopped too.
That can take all of `SHUTDOWN_TIMEOUT`, whatever `HTTP_REQUEST_TIMEOUT` says:
one client that does not read its response is enough. A client that has
gone (its connection reset mid-request) does not hold it: about a second
into the write, its response fails and the request no longer counts. Give the
orchestrator's grace period more than `SHUTDOWN_TIMEOUT`, and under a
supervisor two seconds on top:

- Kubernetes waits 30 s by default (`terminationGracePeriodSeconds`), the
  same as the default timeout: raise it, or lower `SHUTDOWN_TIMEOUT`.
- `docker stop` and Compose wait 10 s by default (`stop_grace_period`);
  the `docker-compose.yml` of `dartisan new` sets 35 s.
- Cloud Run kills a container 10 s after `SIGTERM`, so use
  `SHUTDOWN_TIMEOUT=8s` there.
- With systemd, keep `TimeoutStopSec` above it.

After the last request the server releases what the application holds
(providers, `withShutdown` hooks, connections). When a signal stopped it, or
its own memory limit, that and what your `main` does after `serveWith` have
`SHUTDOWN_TIMEOUT` and two seconds. Then the process ends, and the log says
which step was still running, or that something of the application (a
timer, a listener, an open connection) kept the process. Start a timer
with `runDetached`, or cancel it in the provider's `shutdown`, and it does
not hold the stop.

A proxy or load balancer that checks `/up/ready` notices the `503` only
at its next check, and meanwhile still opens connections; one that waits
in the port's backlog when the port closes is reset, which nginx and Caddy
retry for a `GET` but not for a `POST`. `SHUTDOWN_DRAIN_DELAY` (none by
default) keeps the port accepting that long first, readiness failing and
each response with `Connection: close`: set it to the check interval (the
swap of [Several processes](deployment.md#swapping-to-a-new-release), a
Kubernetes readiness probe). It comes out of the time the requests in
flight have within `SHUTDOWN_TIMEOUT`, so it takes at most half of it (a
longer one is cut, with a warning at the start). Embedded workers are
already stopped during it. It is meant for a stop and a swap: a worker
isolate the supervisor restarts on its own drains with it too, and while
it does, `/up/ready` answers `503` from that isolate and `200` from its
siblings on the same port, so a probe sees readiness flap.

Embedded workers (`serve --embed-queue`, `--embed-scheduler`,
`--embed-worker`) are asked to stop when the server starts draining (on
the signal, on a stop the application asks for, or when a supervisor
gives up after a crash loop), while it answers the requests in flight,
and get the same `SHUTDOWN_TIMEOUT`: a queue worker finishes the job it
runs, and one still running when the timeout ends is killed. The process
ends once both are done, which can be after the last response, so the
grace period above `SHUTDOWN_TIMEOUT` covers them too. A job that a
request dispatches while the server drains may stay in the queue until a
worker takes it (another process's, or this one's once it runs again).
Under a supervisor, `Application.restart` replaces the HTTP worker that
asked and leaves the embedded workers running. On Windows, a parent started with
`APP_PROCESSES` ends its child processes at once, without this drain.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan down --secret / up` | `dartisan down --secret / up` | `PreventRequestsDuringMaintenance` | Same storage/framework/down file; bypass cookie daravel_maintenance. |
| `Log::info($message, $context)` | `Log.info(message, context)` | `Log.info` |  |
| `Log::withContext([...])` | `Log.withContext({...})` | `Log.withContext` |  |
