# Pulse

`daravel_pulse` serves a dashboard, from your application, of what it is
doing: how many requests it answers and how fast, which routes are slow,
which queries are slow, which exceptions it throws, how long the queues are
and which jobs fail. It follows Laravel Pulse, without a database of its
own or an external service: every worker isolate records in memory, and the
page merges them.

```bash
dartisan pub:add pulse
```

`pub:add` adds the dependency, the `.withPulse()` call below (without
middleware: add it before the page leaves local) and the `PULSE_*` settings
to `.env.example`. With `dart pub add daravel_pulse` you register it
yourself:

```dart
// bootstrap/app.dart
import 'package:daravel_pulse/daravel_pulse.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withPulse()
    // ...
    .create();
```

The dashboard is at `/pulse` (`PULSE_PATH`, or `withPulse(path:
'/admin/pulse')`). It refreshes every five seconds and shows the last hour,
6 hours or 24 hours.

## Who can see it

As in Laravel Pulse, the dashboard is open in `APP_ENV=local` only.
Anywhere else (`testing` too) the `viewPulse` gate decides, for the user
the session signed in:

```dart
// bootstrap/policies.dart
gate.define('viewPulse', (user, _) => user is User && user.isAdmin);
```

Without sessions, `Pulse.auth` decides per request: a Daravel addition,
since Laravel Pulse has only the gate. It is kept per isolate, so call it
inside `createApp`, where every worker isolate runs it:

```dart
Pulse.auth(
  (request) => constantTimeEquals(request.header('x-pulse-key') ?? '', key),
);
```

Middleware never opens the dashboard: `withPulse(middleware: [...])` only
runs before that decision. Without it, the dashboard sits behind the `web`
group when the application has sessions, else behind nothing.

`PULSE_ENABLED=false` records nothing and answers 404.

The page has its own Content-Security-Policy, with a fresh nonce for its
inline style and script. Swapped by htmx into the page a link is on, it
would lose its style, which is in its head (htmx 1.x and 2.x keep only the
body), and under that page's policy its script would not run: no card would
fill. So an htmx request for it (`HX-Request: true`, which an `hx-boost`ed link sends)
gets `204` with `HX-Redirect` to the same URL, and htmx loads the dashboard
as a whole page: links to it need no `hx-boost="false"`. The API is
unchanged.

## What it shows

- **Requests.** The count, server errors (5xx), slow requests and the
  average time, with a chart of the period. The dashboard's own polling is
  not counted.
- **Slow requests.** Grouped by route pattern (`/users/{id}`, never the raw
  path), with their count and the slowest.
- **Slow queries.** Grouped by SQL and connection. The bindings are never
  kept, so the values in a `where` do not reach the page.
- **N+1 and query storms.** A request, a job, a scheduled task or a scope that
  you name ([below](#n1-in-jobs-tasks-and-commands)) that ran one statement
  `PULSE_N_PLUS_ONE_THRESHOLD` times, or `PULSE_QUERY_STORM_THRESHOLD` queries
  in all, with the statement and the route or the name. Fast queries add up, so
  no slow query threshold would catch these.
- **Connection waits.** Queries that waited `PULSE_POOL_WAIT_THRESHOLD` for a
  free connection, by connection. These mean the pool is too small, not that
  the database is slow. A transaction counts once, when it takes its connection,
  and SQLite has no pool.
- **Shadow parity drift.** Routes that answered differently from Laravel, with
  `withUpstream(shadowSampleRate:)`: the paths and kinds of the differences,
  never values.
- **Exceptions.** Server errors, and whatever jobs throw (each attempt), grouped
  by class and by the first frame in your code, with the latest message and
  stack trace. The 4xx responses of requests (validation, not found, forbidden)
  are not exceptions here.
- **Queues and jobs.** The pending jobs of each queue in `PULSE_QUEUES`, the
  `failed_jobs` rows of the period (from every worker process, as they come
  from the table), and the slow or failed jobs this server's isolates ran. Past
  500 failed jobs the card says `500+`; a store of your own that is no
  `FailedJobPages` is counted whole.
- **Workers.** Each isolate, the requests it answered, those in flight, and
  the process's memory.
- **Reverb.** With Pusher clients connected ([Broadcasting](broadcasting.md#watching-the-server)),
  each isolate's last report by application: connections, subscriptions by
  channel type, messages in and out since the report before, and the fan-out
  p95. Hidden when no isolate serves Pusher clients.

### N+1 in jobs, tasks and commands

The card shows a request as `GET /orders`, and other work by its kind and its
name:

- `JOB`: a job, on a worker or on the `sync` driver, by the name that the slow
  jobs have. Each attempt counts, also one that fails.
- `TASK`: a scheduled task, by its name (`named`), a scheduled command included.
- `SCOPE`: a scope that you open with a name of your own.

A command is not listed by itself, for it can run for weeks. Name each turn of
its loop, and the turns are:

```dart
while (true) {
  await app.run(() => importNewOrders(), scope: 'poll');
  await Future<void>.delayed(const Duration(seconds: 5));
}
```

A command or a `queue:work` is a process of its own: the dashboard of the
server shows its rows only with `PULSE_STORAGE_DRIVER=database`
([below](#every-server-across-restarts)). By default they stay in the memory of
that process.

Name the turn, not the loop: a scope that is open for more than an hour is not
listed, and its queries count for the job, the task or the request around it, if
there is one. Nor is what a queue worker or the scheduler itself asks the
database.
Without a scope of your own (`app.run` alone is `command`), nothing is counted.

A query counts for the innermost of these. A `sync` job or a named scope in a
request that is past a threshold is listed by itself, and its queries do not
count for the request; the queries of one below the thresholds do, when it ends
before the request does. Requests and
other work have ten places each on the card, so that a large batch does not
hide a page.

Not every repeat is an N+1. A job that reads a table page by page, writes in
batches or pushes many jobs runs one statement often, and is listed too. Look
at the statement: a lookup of one row (`WHERE id = ?`) is the one to load for
all rows at once. Where jobs do so by design, set
`PULSE_WORK_QUERY_THRESHOLD`: from this many queries on, a job, a task or a
scope is listed, in place of the two thresholds, which stay those of requests.

## Settings

| Key | Default | Meaning |
|---|---|---|
| `PULSE_ENABLED` | `true` | `false`: nothing recorded, 404 |
| `PULSE_PATH` | `/pulse` | The dashboard's path |
| `PULSE_SLOW_REQUESTS_THRESHOLD` | `1000` | Milliseconds from which a request is listed |
| `PULSE_SLOW_QUERIES_THRESHOLD` | `1000` | Milliseconds from which a query is listed |
| `PULSE_N_PLUS_ONE_THRESHOLD` | `5` | Repeats of one statement in a request, a job, a scheduled task or a named scope that are listed |
| `PULSE_QUERY_STORM_THRESHOLD` | `25` | Queries in one of these that are listed, whatever they are |
| `PULSE_WORK_QUERY_THRESHOLD` | the two above | Queries from which a job, a scheduled task or a named scope is listed, in place of the two above; Daravel's own |
| `PULSE_POOL_WAIT_THRESHOLD` | `20` | Milliseconds of waiting for a connection that are listed |
| `PULSE_PARITY_DRIFT_THRESHOLD` | `5` | Drifts of one route in the period from which the Shadow parity drift card marks it; Daravel's own |
| `PULSE_SLOW_JOBS_THRESHOLD` | `1000` | Milliseconds from which a job is listed |
| `PULSE_QUEUES` | `default` | Queues of the default connection whose size is shown |
| `PULSE_PUBLISH_SECONDS` | `5` | How often a worker sends its report, under a supervisor, or writes to the database storage |
| `PULSE_STORAGE_DRIVER` | `process` | `database`: every server writes to the tables of `CreatePulseTables` (below) |
| `PULSE_DB_CONNECTION` | the default | The connection of the `database` storage, and of `CreatePulseTables` |
| `PULSE_STORAGE_ALLOW_SQLITE` | `false` | `true` lets the `database` storage use SQLite (one server, tests) |

The threshold keys are Laravel Pulse's, so one `.env` serves both.

## How it works

Each isolate keeps a `PulseRecorder`: request counts by minute, and the
slow requests, slow queries, exceptions and jobs in ten-minute buckets,
grouped (at most 50 groups of a kind per bucket), for 24 hours. Memory stays
bounded however busy the server is, and so does what a worker sends. The first
50 keep their places, which need not be the slowest: a card says how many more
there were.

With `APP_ISOLATES` above 1, an isolate that recorded something sends it to
the coordinator a few seconds later (`PULSE_PUBLISH_SECONDS`): only the ten
minutes it recorded in, not the whole day. The isolate answering the
dashboard merges what every worker sent, of the period shown, with its own
report. A worker that crashes takes its report with it. Embedded
workers ([deployment](deployment.md#one-process-embedded-queue-and-scheduler)) send theirs in the same way, also
beside a server with one isolate. By default
data lives in the process: a restart starts from zero, and two servers
behind a load balancer each show their own.

### Every server, across restarts

With `PULSE_STORAGE_DRIVER=database` the data goes to the database, so that
the dashboard of any server shows every server and a restart keeps the
day's history. List the tables' migration:

```dart
.withPulse()
.withMigrations([...migrations, const CreatePulseTables()])
```

```dotenv
PULSE_STORAGE_DRIVER=database
# PULSE_DB_CONNECTION=pulse   (another connection; the default otherwise)
```

The store is a database server: PostgreSQL, MySQL or MariaDB. SQLite is
refused at boot, since a write waiting for its lock blocks the isolate
and its requests; `PULSE_STORAGE_ALLOW_SQLITE=true` allows it for one
server or tests. `CreatePulseTables` makes the tables on
`PULSE_DB_CONNECTION` (or on `CreatePulseTables(connection: ...)`), only
those not there yet: with Pulse on a connection of its own,
`migrate:fresh` empties the default connection and runs it again without
error, and a rollback drops only the tables there that are empty: one with
rows stays, and the log names the statement that drops it. The `instance` columns hold 160 characters, so their indexes fit
InnoDB's 768-byte keys with 4 KB pages.

Each isolate of each server writes what it recorded a few seconds after
recording something (`PULSE_PUBLISH_SECONDS`, one transaction, none while
idle), before its dashboard reads, and once more when the application
stops (waiting five seconds at most, then logging what was lost). An
isolate runs one write at a time. It writes its own rows only (its minutes
and ten-minute buckets, each whole), so servers never wait on each other;
each write is numbered, so one taken earlier that arrives late changes
nothing, whatever the clock does, and its data goes out with the next
write. A server dies with what it recorded since its last write, a few
seconds at most. A write is never part of a transaction of the
application: one asked for by a dashboard request inside a transaction
runs on a connection of its own. Called directly inside such a
transaction, or inside a transaction on another connection that itself
runs inside one on the storage's connection, the database storage's
`store` writes nothing and answers `false` rather than become part of that
transaction, whose rollback would lose the data; the next write has it. The
dashboard's reads that use the transaction's connection (the database
storage, any storage the application binds, the database queue's sizes
and failed jobs) are a savepoint of that transaction, so one that fails
(the tables not made yet) does not end it on PostgreSQL. Those reads are
not cut off after five seconds: they wait as the application's own
queries do, so the savepoint is over before the dashboard answers. On
MySQL and MariaDB the driver's client deadline is off inside a
transaction too, so such a read has no deadline but the server's lock
wait timeout. A read that uses no such connection (a Redis, memory or
sync queue, failed jobs kept in memory, a database storage on another
connection) keeps the five seconds. A queue driver of the application
(`QueueManager.extend`) is read as one that may use the transaction's
connection, unless it implements `NonDatabaseQueueDriver`. Pulse resolves
the driver once per size read. If the factory throws, the size is unknown.
For database storage, queues and failed jobs, Pulse checks the transaction
on the implementation's own `DatabaseManager` and connection. A storage, queue
or failed-job store of the application counts as one that may use any open
transaction, whatever its `DatabaseManager`. So a read of it inside a
transaction has no deadline, and one that waits for that transaction to commit
waits forever.

If the read ends the transaction (a MySQL deadlock, or a lock wait timeout
with `innodb_rollback_on_timeout`), Pulse throws
`PulseTransactionEndedException` even if a storage wrapper swallowed the
error. The same applies when PostgreSQL refuses the savepoint because an
earlier statement already aborted the transaction. Pulse checks
`transactionUsableOn` without issuing a query that listeners would see.
The exception identifies the affected `connections` and carries the read
or savepoint error as its `cause`. Let it reach `DB.transaction(attempts: n)`
to retry a deadlock. If you catch it and return normally, the affected
level still fails and its `afterCommit` callbacks never run.

What a write left out or failed to store is tried again by its timer a few seconds later, with nothing new
recorded. On MySQL the first writes of many servers at once insert
without locking gaps, and a write that still meets a deadlock is tried
again (five attempts). Nothing is written once the application has
stopped: a write still waiting behind a slow one when the five seconds of
the stop run out never starts. A group too long for a `TEXT` column
(65,535 bytes) has its texts shortened. Groups are keyed by a SHA-256
digest of what they have in common (the whole SQL, say), so the texts
shown can be cut (SQL at 1,000 characters) without merging two groups
or splitting one. The dashboard waits two seconds at most for its
isolate's write, then reads what is stored (five seconds at most outside
a transaction on the storage's connection, as above, else it shows its
own server), at most 5,000 entries of a card, those of the
newest buckets: past them, the card leaves the oldest out. One query reads the
entries of all cards, so an ordinary load of the page is five queries over any
range. The sizes of the queues and the failed jobs come on top when they are in
the database, and so do the writes of what this isolate has just recorded and,
once a minute, the removal of old rows. Rows older than
a day are removed outside the writes, a few hundred at a time, by one
isolate of the cluster at a time, which stops when another took its lease
over or the lease ran out. Each delete checks again, in the statement,
that its rows are still old and the lease still held: a server that wrote
meanwhile keeps its row, and an isolate that stalled past its lease
deletes nothing. Each
isolate is named after its server: the host name, then the isolate
(`web-1/daravel-worker-2`, a very long name shortened with a hash); the
Workers card and the memory are those of the ones that wrote in the last
two minutes, and what the others recorded still counts. The dashboard allows a minute of clock
difference between servers. Pulse's own queries and transactions are not
listed as the application's. Without the tables, the log says to run
`CreatePulseTables`, and the dashboard shows the server it runs on. A
`PulseStorage` of your own, bound with `withBindings`, replaces the
database one.

The tables are `daravel_pulse_workers`, `daravel_pulse_minutes`,
`daravel_pulse_entries` and `daravel_pulse_leases` (who prunes). Laravel Pulse stores its data in `pulse_*` tables
of another shape; the names keep apart, so a Laravel application sharing
the database keeps its own dashboard. Laravel's `PULSE_INGEST_DRIVER=redis`
and `pulse:work` are not needed here: each isolate already gathers its
requests in memory and writes them in one batch every few seconds, where
Laravel writes on every request. For metrics beyond a day, export
`/metrics` to Prometheus ([Operations](operations.md)).
