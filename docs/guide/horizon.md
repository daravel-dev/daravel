# Horizon (daravel_horizon)

`daravel_horizon` runs queue workers under supervisors, as Laravel Horizon
does. A supervisor is a named pool of workers on some queues of one queue
connection. Each worker is an isolate of the same process, with an
application of its own. One master per process starts the workers, sizes
each pool by the load of its queues, starts a new worker when one exits and
kills a worker whose job runs past its timeout. A dashboard shows the
queues, the workers and the jobs that completed or failed.

`dartisan queue:work` ([Queues](background.md#queues)) is one worker on
fixed queues. Use Horizon when you want several workers in one process,
pools that follow the load, a job that blocks its worker to be stopped, or
the dashboard.

## What it needs

- **A queue that every isolate reads**: `QUEUE_CONNECTION=database` (the
  `jobs` table of `CreateJobsTable`, which a Laravel application can share)
  or `QUEUE_CONNECTION=redis` ([daravel_redis](redis.md)). The `sync` queue
  runs a job where it is dispatched and the `memory` queue belongs to one
  isolate, so workers in other isolates get nothing from them.
- **PostgreSQL, MySQL or MariaDB under the database queue in production.**
  On a SQLite file a killed worker keeps the write lock until the process
  restarts. `dartisan horizon` warns about it when it starts, and the
  supervisor embedded in the server refuses to run unless
  `HORIZON_ALLOW_SQLITE=true` (for development).
- **A store** for what the dashboard shows: `process` (the default, nothing
  to set up), `database` or `redis`. See [Stores](#stores).

## Installing

```bash
dart pub add daravel_horizon      # or: dartisan pub:add horizon
```

`daravel_horizon` comes with 1.28.0: name the same version for it, for
`daravel` and for every other Daravel package the application uses.

```yaml
dependencies:
  daravel: ^1.28.0
  daravel_horizon: ^1.28.0
  dartisan_cli: ^1.28.0
```

`withHorizon` registers the supervisors, the store and the dashboard, and
`horizonCommands` are the `dartisan` commands. `dartisan pub:add horizon`
writes both and adds `HORIZON_*` lines to `.env.example`.

```dart
// bootstrap/app.dart
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';

Application createApp() => Application.configure(basePath: '.')
    .withMigrations(const [CreateJobsTable()])
    .withHorizon(
      createApp: createApp,
      plans: const [
        SupervisorPlan(
          name: SupervisorName('supervisor-1'),
          queues: [QueueName('high'), QueueName('default')],
          maxProcesses: 8,
        ),
      ],
    )
    .create();
```

```dart
// bootstrap/commands.dart
import 'package:daravel_horizon/commands.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

final List<CommandFactory> commands = [...horizonCommands];
```

`createApp:` takes the application's own factory, a top-level function:
every worker isolate builds its application with it. `bin/dartisan.dart`
gives `commands` to `DartisanRunner`, as in every application; the commands
are a library of their own (`commands.dart`), so the server does not compile
the CLI. Without `plans:` there is one supervisor, `supervisor-1`, with one
worker on the `default` queue.

## Supervisors

A `SupervisorPlan` describes one supervisor:

| Field | Default | Meaning |
| :-- | :-- | :-- |
| `name` | required | `SupervisorName('web')`. Its workers are named `horizon-web-1`, `horizon-web-2`, ... |
| `connection` | `QUEUE_CONNECTION` | The queue connection |
| `queues` | `[QueueName('default')]` | The queues, in priority order |
| `balance` | `BalanceStrategy.auto` | How the workers are spread over the queues |
| `autoScalingStrategy` | `AutoScalingStrategy.time` | What `auto` sizes the pool by: `time` or `size` |
| `minProcesses`, `maxProcesses` | `1`, `1` | The fewest and the most workers. `minProcesses: 0` leaves an idle `auto` pool without workers |
| `balanceMaxShift` | `1` | The most workers added or removed per evaluation |
| `balanceCooldown` | 3 s | The time between two evaluations of an `auto` pool |
| `maxJobs`, `maxTime` | none (`0` too) | A worker exits after that many jobs or that long, and a new one starts |
| `tries`, `backoff`, `timeout` | none | Override those of the jobs |
| `sleep` | 3 s | The wait of an idle worker between polls |
| `force` | `false` | The workers take jobs while the application is down too ([Maintenance mode](deployment.md#maintenance-mode)) |
| `nice` | `0` | Accepted for parity with Laravel Horizon; it has no effect on isolates |

`plans:` are the supervisors of every environment (`defaults` in
`config/horizon.php`). `environments:` holds plans per `APP_ENV`: a plan
there takes the place of the plan with the same name, and a plan with a new
name is added. `waits:` gives queues their target wait.

```dart
.withHorizon(
  createApp: createApp,
  plans: const [
    SupervisorPlan(
      name: SupervisorName('web'),
      queues: [QueueName('high'), QueueName('default')],
      maxProcesses: 8,
      balanceMaxShift: 2,
    ),
    SupervisorPlan(
      name: SupervisorName('reports'),
      queues: [QueueName('reports')],
      balance: BalanceStrategy.off,
      maxProcesses: 1,
      timeout: Duration(minutes: 5),
    ),
  ],
  environments: const {
    'local': [
      // Takes the place of the whole `web` plan: name every field again.
      SupervisorPlan(
        name: SupervisorName('web'),
        queues: [QueueName('high'), QueueName('default')],
        maxProcesses: 2,
      ),
    ],
  },
  waits: {
    'database:high': 15.seconds,
    'database:default': 60.seconds,
  },
)
```

The keys of `waits` are `connection:queue`, and a queue without an entry
has a target wait of 60 seconds. `Duration.zero` means no target: no
`LongWaitDetected` for that queue, as in Laravel. The map used without `waits:` names
`database:default` only, and a key that no supervisor works is a
configuration warning: pass `waits:` when the queue connection is not
`database` or no supervisor works `default`.

### Balance strategies

| `balance` | Pool | Workers |
| :-- | :-- | :-- |
| `off` | `maxProcesses`, fixed | Each polls every queue in priority order, as `queue:work --queue=a,b` |
| `simple` | `maxProcesses`, fixed | Split evenly between the queues; the remainder goes to the first queue |
| `auto` | Starts at `minProcesses`, then follows the load | Shared between the queues by their need |

### What the auto-scaler decides

Every `balanceCooldown` the master evaluates each `auto` supervisor with
`decide`, a pure function of the plan, the size of the pool and, per queue:

- `Q`, the jobs waiting, and the wait of the oldest job that is ready to
  run;
- `λ`, the jobs a second, and `T`, their average run time, measured over
  the jobs of that queue that finished in the last minute (from the store).
  Both are smoothed from one evaluation to the next: a new measure counts
  for `HORIZON_EWMA_ALPHA` (0.3) and the value before it for the rest.
  Until a run time has been measured, `T` is one second;
- `W`, the queue's target wait (`waits`).

It then decides:

1. **The need of each queue.** `time`: `ceil(Q·T / W + λ·T)` workers, enough
   to drain the backlog within the target wait and keep up meanwhile.
   `size`: `ceil(Q / HORIZON_JOBS_PER_PROCESS)`. With 120 jobs waiting, a
   run time of one second, three jobs a second and a target of 60 seconds,
   `time` needs 120·1/60 + 3·1 = 5 workers.
2. **The pool.** The sum of the needs, held between `minProcesses` and
   `maxProcesses`.
3. **Up.** A pool below that grows at this evaluation, by at most
   `balanceMaxShift`.
4. **Down.** A pool above that shrinks, by at most `balanceMaxShift`, only
   after two evaluations in a row in which the oldest job of every queue
   waited less than half its target. The count then starts again, so a pool
   shrinks at most every second evaluation. Idle workers are stopped first;
   a busy one finishes its job.
5. **The spread.** Workers go to the queues in proportion to their need. A
   queue with waiting jobs gets at least one while any is left, and the
   rest poll every queue in priority order.

`balanceCooldown` is the time between evaluations; there is no other
cooldown. When an evaluation is still running as the next one falls due,
the next one is skipped.

When the oldest job of a queue has waited longer than its target, the
application's events get a `LongWaitDetected` (`connection`, `queue`,
`wait`, `threshold`), at most once per queue every five minutes: listen for
it ([Events](background.md#events)) to be told. The waits are read when a
supervisor is evaluated: for `off` and `simple`, once, when Horizon starts.

### Settings

The other settings come from `.env`:

| Setting | Default | Meaning |
| :-- | :-- | :-- |
| `HORIZON_ENABLED` | `true` | `false` runs no supervisor and answers 404 on the dashboard |
| `HORIZON_NAME` | `horizon` | The name of this Horizon in the signal store and in `/api/masters` |
| `HORIZON_PATH` | `/horizon` | Where the dashboard is served; `/` is allowed |
| `HORIZON_STORE` | `process` | `process`, `database` or `redis`; anything else is a configuration error |
| `HORIZON_STORE_CONNECTION` | the default one | The database connection of the `database` store, or the Redis connection of the `redis` store |
| `HORIZON_STORE_MAX_PER_STATUS` | `10000` | The most jobs the `redis` store lists per status; below 1 is a configuration error |
| `HORIZON_KILL_GRACE` | `10` | Seconds a job may run past its timeout before its worker is killed |
| `HORIZON_SHUTDOWN_TIMEOUT` | `30` | Seconds `dartisan horizon` waits for running jobs when it stops, before it kills their workers ([Stopping](#stopping)); `0` waits for none. Below 0 or not a whole number stops the boot |
| `HORIZON_HEARTBEAT_MS` | `1000` | How often a worker reports to the master. Below 50 is a configuration error; below 250 a warning outside `APP_ENV=testing` |
| `HORIZON_MEMORY_LIMIT` | `0` | Megabytes of resident memory of the process past which workers are replaced, one at a time, an idle one first; `0` for no limit |
| `HORIZON_QUARANTINE_AFTER` | `2` | A job that brought its worker down this many times is moved to `failed_jobs` |
| `HORIZON_EWMA_ALPHA` | `0.3` | The smoothing of `λ` and `T`: above 0, at most 1 |
| `HORIZON_JOBS_PER_PROCESS` | `100` | Waiting jobs per worker of the `size` strategy |
| `HORIZON_IDLE_TX_TIMEOUT` | unset | Seconds of `DB_IDLE_TRANSACTION_TIMEOUT` given to the workers when the environment sets none. Unset: the longest plan `timeout` (60 s for a plan without one) plus `HORIZON_KILL_GRACE` plus three heartbeats, 73 s with the defaults. `0`: none |
| `HORIZON_ALLOW_SQLITE` | `false` | Lets the embedded supervisor run on a SQLite file queue (development only) |
| `HORIZON_FAST_TERMINATION` | `false` | Read for parity with Laravel Horizon; nothing uses it |

## Running it

```bash
dart run bin/dartisan.dart horizon                       # a process of its own
dart run bin/dartisan.dart horizon --dashboard=:8090     # with the dashboard
dart run bin/dartisan.dart serve --embed-worker=horizon  # in the HTTP server
```

`SERVER_EMBED_WORKERS=horizon` embeds it as the flag does
([Operations](operations.md#embedded-workers-and-coordinator-services)).
Every worker boots the application in its own isolate, with its own
database connections: count the `maxProcesses` of every supervisor into the
[connection budget](operations.md#database-connections).

### Stopping

- **`dartisan horizon`** stops its supervisors on `SIGINT`, on `SIGTERM`
  (not watched on Windows) and on `dartisan horizon:terminate`. Every
  worker is told to stop: it finishes the job it runs and exits. Workers
  still running after `HORIZON_SHUTDOWN_TIMEOUT` (30 seconds by default)
  are killed (reason `shutdown`), and the job each one ran is available
  again at once, its attempt counted
  ([below](#killed-and-crashed-workers)). The command then prints
  `Horizon stopped.` and its process ends with exit code 0. After a kill on
  a SQLite file queue ([below](#killed-and-crashed-workers)) it waits
  `HORIZON_KILL_GRACE` instead of `HORIZON_SHUTDOWN_TIMEOUT`, prints why it
  stopped instead and ends with exit code 75, for a process manager to
  restart it. In 1.28.0-rc.1 the process does not end after either
  message: the process manager has to kill it.
- **The embedded supervisor** stops with the server. Its workers get three
  quarters of the server's shutdown timeout
  ([Graceful shutdown](operations.md#graceful-shutdown)) to finish;
  `HORIZON_SHUTDOWN_TIMEOUT` does not apply. Workers still running then
  are killed (reason `shutdown`) and their jobs handed back, as above.
  `horizon:terminate` stops the supervisors and leaves the server running;
  they start again when the server is started again.
- **`horizon:pause`** makes every worker stop taking jobs while the running
  ones finish; `horizon:continue` lets them take jobs again. An `auto`
  supervisor keeps its number of workers while it is paused, and, unless it
  has `force`, while the application is down.

### Under an orchestrator

Kubernetes, systemd, Docker and Supervisor send `SIGTERM`, wait a grace
period, then kill the process: Kubernetes `terminationGracePeriodSeconds`
(30 by default), systemd `TimeoutStopSec`, `docker stop --timeout` (`-t`,
10 by default), Supervisor `stopwaitsecs` (10 by default). Set
`HORIZON_SHUTDOWN_TIMEOUT` a few seconds below that grace period, so
Horizon kills its own workers and hands their jobs back before the process
is killed. With both defaults at 30 seconds (Horizon's and Kubernetes'),
the kubelet may send `SIGKILL` at the very moment Horizon hands the jobs
back. A job the process manager kills instead stays reserved until
`QUEUE_RETRY_AFTER`.

```yaml
# Kubernetes: 60 s to stop, Horizon done in 50.
spec:
  terminationGracePeriodSeconds: 60
  containers:
    - name: horizon
      args: ["dart", "run", "bin/dartisan.dart", "horizon"]
      env:
        - name: HORIZON_SHUTDOWN_TIMEOUT
          value: "50"
```

How the three numbers relate:

- **Job timeouts below `HORIZON_SHUTDOWN_TIMEOUT`.** A job that runs for
  less than the deadline finishes before its worker stops. A longer one
  may be cut short: its attempt counts, and it runs again only if it has
  tries left (`tries` is 1 by default, so it then fails with
  `MaxAttemptsExceededException` and waits in `failed_jobs` for
  `queue:retry`). Give such jobs more tries, or a grace period long enough
  for their timeout.
- **`QUEUE_RETRY_AFTER` above every job timeout plus `HORIZON_KILL_GRACE`**,
  as [below](#timeouts-and-retry_after). It is how long a job stays
  reserved when no one hands it back, as when the process is killed before
  Horizon's deadline.
- **`HORIZON_SHUTDOWN_TIMEOUT` below the grace period.** Above it, the
  process manager kills Horizon first, and the jobs it ran come back only
  after `QUEUE_RETRY_AFTER`.

### Timeouts and `retry_after`

A worker that runs a job is judged by that job, not by its heartbeats: a
handler doing synchronous work blocks its isolate and sends none. The
master kills the worker once the job has run past its timeout (the plan's
`timeout`, otherwise the job's own) plus `HORIZON_KILL_GRACE`, and at the
latest one heartbeat (at least a second) before the queue may hand the job
to another worker, which is what `QUEUE_RETRY_AFTER` sets. The attempt
counts. The job is then available again at once, or fails at its next
reservation when it has no tries left, its `retryUntil` has passed, it has
reached `maxExceptions` or it has `failOnTimeout`.
[Attempts, timeouts and `retry_after`](background.md#attempts-timeouts-and-retry_after)
has the rules, the reservation a running job keeps extending, and the known
limits.

- `QUEUE_RETRY_AFTER` must leave a job at least a second before that kill.
  With the default heartbeat, boot refuses less than 3 on the database
  queue and less than 2 on the Redis queue.
- A plan `timeout` plus `HORIZON_KILL_GRACE` above `QUEUE_RETRY_AFTER` is a
  configuration warning: a job that blocks its worker is then killed by
  `retry_after`, before its timeout.

### Killed and crashed workers

| What happened | The worker | Its job |
| :-- | :-- | :-- |
| The job ran past its limit (reason `timeout`) | Killed and replaced | As above; never counted towards `HORIZON_QUARANTINE_AFTER` |
| A worker did not finish booting its application within a minute (reason `boot`) | Killed and replaced after the delay below | It had taken none |
| An idle worker sent nothing for four heartbeats (reason `lease`) | Killed and replaced | It had reported none. A job it had reserved but not reported yet comes back after `retry_after` |
| The worker went down on its own while it ran a job | Replaced | Available again at once. A job that did this `HORIZON_QUARANTINE_AFTER` times is moved to `failed_jobs` with a `JobQuarantinedException` and leaves its queue; `queue:retry` runs it again |
| The process passed `HORIZON_MEMORY_LIMIT` | Told to stop, and replaced once it is gone | It finishes |
| Horizon stopped, and the job still ran at `HORIZON_SHUTDOWN_TIMEOUT` (or, embedded, three quarters of `SHUTDOWN_TIMEOUT`) (reason `shutdown`) | Killed, not replaced | Available again at once, its attempt counted; never counted towards `HORIZON_QUARANTINE_AFTER`. A job within a heartbeat of `retry_after`, reserved but not reported yet, or of a worker whose exit was not heard within a second, comes back after `retry_after` |

"Available again at once" holds only while the job is still the
reservation the worker held. The master hands it back with the attempt the
worker last reported, and the memory, database and Redis queues check it
(`AttemptReclaimableQueueDriver`): a job that left the worker just before
it went down (released, or failed with tries left) and that another worker
reserved since stays with that worker, and the master logs that it was no
longer the killed worker's reservation. On Redis the worker reports the identity of
its reservation too (`ReservationReclaimableQueueDriver`), so the same holds
for a job that was retried since and has as many attempts again. A queue driver
of your own that
implements only `ReclaimableQueueDriver` is reclaimed by id, as before.
Laravel Horizon hands no job back: there a killed worker's job waits for
`retry_after`. A job whose worker went down while Horizon stops does so too
when the queue or the store takes longer than the rest of the shutdown
timeout (two seconds at least).

In a supervisor with `balance` `off` or `simple`, the replacement of a
worker that was killed, went down or could not boot its application starts
after a delay: as many seconds
as the supervisor lost workers that way in the last minute, and one minute
after more than five. An `auto` supervisor does not wait for that delay:
its next evaluation sizes the pool again from the workers it has left:
up to `minProcesses` at once, and from there by at most `balanceMaxShift`.

A killed isolate leaves its database connections open while the process
lives. On PostgreSQL, MySQL and MariaDB the master ends those sessions
through the driver before it hands the job back, so their locks are
released; `HORIZON_IDLE_TX_TIMEOUT` is the reserve on the server's side,
and all there is for a worker killed in a boot that blocks its isolate:
that one never told the master of its sessions.
SQLite has no such call, which is why it is for development only: after
a kill on a SQLite file queue, `dartisan horizon` stops its supervisors,
because only a new process frees the lock. There an idle worker is also
given its `busy_timeout` plus two heartbeats before it counts as gone, when
that is longer than four heartbeats (7 seconds with the defaults).

## Stores

`HORIZON_STORE` says where Horizon keeps what the dashboard shows: the jobs
that finished (name, queue, tags, run time, worker, the first line of an
error), their counts, the monitored tags and the metric snapshots. Pending
jobs are read from the queue, a failed job's payload and exception from
`failed_jobs`, and the master's status from the queue's signal store.

| Store | Where | Needs | Keeps |
| :-- | :-- | :-- | :-- |
| `process` (default) | The memory of the process that runs Horizon, shared by its isolates | Nothing. The dashboard must be served by that process: `serve --embed-worker=horizon`, or `horizon --dashboard` | At most 1 000 jobs per status; gone when the process ends |
| `database` | The tables `horizon_jobs`, `horizon_job_counts`, `horizon_job_tags`, `horizon_monitored_tags` and `horizon_snapshots`, on `HORIZON_STORE_CONNECTION` | `CreateHorizonTables()` in `withMigrations` | No limit on the number of jobs |
| `redis` | Keys that start with `REDIS_PREFIX` and the hash tag `{daravel:horizon}`, on `HORIZON_STORE_CONNECTION` | `daravel_redis` and `withRedis()`; without it the boot stops | At most `HORIZON_STORE_MAX_PER_STATUS` jobs per status; the counts are kept apart and not cut by that limit |

`CreateHorizonTables` makes its tables on `HORIZON_STORE_CONNECTION` when
`HORIZON_STORE` is `database`, only those not there yet. The `migrations`
table stays on the default connection. On another connection a rollback drops
only the tables that are empty. One with rows stays, and the log names it, the
connection and the statement that drops it. An application that ran the
migration before it chose this connection has the tables on the default one
and the migration recorded as run, so `migrate` has nothing to do: the log
then says which connection has no tables. Run `delete from migrations where
migration = '0001_01_01_000010_create_horizon_tables'` on the default
connection, then `dartisan migrate`. The old tables stay until you drop them.

Every store keeps completed and silenced jobs for 60 minutes, failed jobs
and the jobs of monitored tags for 7 days, and the last 24 snapshots per
job name and per queue. `withHorizon` has no parameter for these times. The
`database` store keeps the counts behind its snapshots for two and a half
hours: take a snapshot each hour at least, or it misses jobs.

The `database` and `redis` stores let a dashboard in another process, or on
another machine, read what the workers recorded. Both buffer the records
and write them in batches (every 250 ms or 100 jobs), outside the job's own
transaction, and once more at shutdown. A record that cannot be written is
dropped and counted in the metric `horizon_store_dropped_total`: recording
never holds a job back. The `database` store trims up to 100 expired rows
per table as it writes, at most once a second, and `dartisan horizon:prune`
trims them all; on a SQLite file it suits development. Every key of the
`redis` store but the set of monitored tags expires by itself.

A metric snapshot holds, per job name and per queue, the jobs that finished
since the previous snapshot and their average run time. With
`HORIZON_STORE=database` a snapshot counts the jobs that were there when the
one before it was taken: the first counts nothing, and each job shows one
snapshot later. The running Horizon takes one when `horizon:snapshot` asks for
it:

```dart
// routes/console.dart
void consoleRoutes(Schedule schedule) {
  schedule.command('horizon:snapshot').everyFiveMinutes();
  schedule.command('horizon:prune').daily(); // for the database store
}
```

## The dashboard

`withHorizon` serves the dashboard at `HORIZON_PATH`: the page at `/horizon`
and at `/horizon/{tab}` (`dashboard`, `monitoring`, `metrics`, `workload`,
`pending`, `completed`, `silenced`, `failed`), and its JSON API under
`/horizon/api`. `dartisan horizon --dashboard=[host]:port` serves these
routes, and only these, from the process that runs Horizon; the host is
`127.0.0.1` when left out. That server applies the request limits and
timeouts `serve` reads from the environment (`HTTP_MAX_HEADERS`,
`HTTP_MAX_QUEUE_DELAY`, `HTTP_REQUEST_TIMEOUT` and the others of
[Configuration](configuration.md#common-variables)), and a value `serve`
refuses stops the command before its supervisors start. With
`HORIZON_ENABLED=false` every route is a 404.

### Who may open it

Every request, to the page and to the API, is authorized after the route
middleware by `DashboardGate`, the rule that Daravel's dashboards share:

1. `APP_ENV=local`: open. No other environment is, `testing` included.
2. Otherwise the callback given to `HorizonDashboard.auth` decides, when
   there is one.
3. Otherwise the `viewHorizon` gate decides, when it is defined.
4. Otherwise the answer is 403.

A callback or gate that throws denies the request, and the error is logged.
Middleware never opens the dashboard: it only brings the session and its
user. Without `middleware:`, the dashboard sits behind the `web` group when
the application has one (`withSession()`), so the gate sees the signed-in
user:

```dart
.withPolicies(
  (gate) => gate.define('viewHorizon', (user, _) => user?.authIdentifier == 1),
)
```

Without sessions there is no user. Decide per request instead, for example
on a secret header that a proxy adds:

```dart
HorizonDashboard.auth(
  (request) =>
      constantTimeEquals(request.header('x-horizon-key') ?? '', horizonKey),
);
```

The callback is kept per isolate: set it inside `createApp`, not in
`main()`, so that every isolate of the server has it. A `middleware:` entry
that the application does not register stops the boot.

Payloads are shown without the hidden Context
([Context](background.md#context)) and with the values of `LOG_REDACT` keys
replaced, as in the logs.

The page has its own Content-Security-Policy, with a fresh nonce for its
inline style and script. Swapped by htmx into a page that links to it, it
would lose its style, which is in its head (htmx 1.x and 2.x keep only the
body), and its script would not run under that page's policy, which does
not list the nonce. An htmx request for a tab (`HX-Request: true`, which an
`hx-boost`ed link sends) therefore gets `204` with `HX-Redirect` to the
same URL, and htmx loads it as a whole page instead of swapping it in.

### JSON API

The routes carry Laravel Horizon's names (`horizon.stats.index`, ...);
`stream` and `retry-all` are additions, and so is `horizon.view`, the route
of a dashboard tab. Paths are under `HORIZON_PATH/api`.

| Method and path | Answers |
| :-- | :-- |
| `GET /stats` | Status, whether the application is `down` (`null` when its maintenance store does not say within a second), jobs a minute, jobs of the past hour, failed jobs of the past week, workers, estimated wait per queue |
| `GET /workload` | Each queue of each supervisor: jobs waiting, workers, estimated wait in seconds |
| `GET /masters` | The master's state and the workers of each supervisor |
| `GET /stream` | Server-sent events: `stats` and `workload` every second |
| `GET /monitoring`, `POST /monitoring` (`tag`), `GET` and `DELETE /monitoring/{tag}` | The monitored tags; start monitoring one; its jobs; stop monitoring it |
| `GET /metrics/jobs`, `/metrics/jobs/{name}`, `/metrics/queues`, `/metrics/queues/{queue}` | The names that have snapshots, and the snapshots of one |
| `GET /jobs/pending`, `/jobs/completed`, `/jobs/silenced`, `/jobs/failed` | Lists, paged with `limit` (50, at most 500) and `starting_at` |
| `GET /jobs/{uuid}`, `GET /jobs/failed/{uuid}` | One recorded job; a failed one with its payload and exception |
| `POST /jobs/retry/{uuid}` | Pushes a failed job back onto its queue. 409 while the job is still in it (Redis): its worker has not removed it yet |
| `POST /jobs/retry-all` | Pushes back at most 1 000 failed jobs, or 10 seconds' worth, per request. It answers how many are `remaining`; call again with the `after` and `up_to` it gave. 409 while another one runs |

## Commands

| Command | Does |
| :-- | :-- |
| `horizon [--dashboard=[host]:port]` | Runs the supervisors in this process |
| `horizon:status` | Prints whether Horizon is `running`, `paused` or `inactive`, and whether its workers wait because the application is down, or that this is not known; exit code 1 when inactive |
| `horizon:list` | The workers: name, supervisor, queues, jobs processed, busy; then the last attempts killed past their timeout |
| `horizon:supervisors` | Each supervisor: queues, workers out of `minProcesses..maxProcesses`, balance, and whether it is `running`, `paused` or `inactive` |
| `horizon:pause`, `horizon:continue` | Every worker stops taking jobs; takes them again |
| `horizon:pause-supervisor <name>`, `horizon:continue-supervisor <name>` | The same for one supervisor |
| `horizon:terminate [--wait]` | The workers finish their jobs and Horizon stops; `--wait` waits until it is inactive, for 10 minutes at most. It fails when Horizon does not say by then that it stopped, also when it wrote no status any more: whether its workers have ended is not known then |
| `horizon:clear [--queue=default] [--connection=] [--force]` | Deletes every job of a queue; in production only with `--force` |
| `horizon:forget <id>`, `horizon:forget --all` | Deletes one failed job, by id or uuid, or all of them |
| `horizon:snapshot` | Asks the running Horizon to take a metric snapshot |
| `horizon:prune` | Deletes the `database` store's rows past their retention; the other stores trim themselves |

The commands that talk to a running Horizon (all but `horizon`, `clear`,
`forget` and `prune`) go through the queue's signal store
(`QUEUE_SIGNAL_STORE`, see [Queues](background.md#queues)): with the
database queue the `file` store, which reaches one machine. The master reads
commands every second and writes its status every five; a master silent for
15 seconds reads as `inactive`.

## Differences from Laravel Horizon

- **Workers are isolates of one process**, not processes. `nice` has no
  effect, `HORIZON_MEMORY_LIMIT` measures the whole process (isolates share
  a heap), and a plan has no `memory` of its own.
- **Redis is optional.** Horizon works the database queue as well as the
  Redis one, and keeps its data in the `process` store unless
  `HORIZON_STORE` says `database` or `redis`. With the `process` store, a
  dashboard served by another process than the one running Horizon shows
  nothing.
- **`plans:` run in every environment**, also in one that `environments:`
  does not list, and a plan in `environments:` takes the place of the whole
  plan of that name. Laravel Horizon merges each supervisor of an
  environment over `defaults` option by option (a supervisor named only in
  `defaults` runs in every environment it lists) and starts nothing in an
  environment it does not list.
- **There is no `config/horizon.php`.** Plans are Dart, the rest is
  `HORIZON_*`. `HorizonConfig` has `trim`, `silenced` and `silencedTags`,
  but no setting and no parameter of `withHorizon` fills them: no job is
  silenced and the retention times are the ones above.
- **A pool shrinks only after two calm evaluations in a row.**
- **Plan options.** `autoScalingStrategy` is `time` or `size`; Laravel
  Horizon's `log` and the `rest` option are not there.
- **No notifications.** `LongWaitDetected` is dispatched to the
  application's events and nothing else is sent.
- **A job killed past its timeout** is recorded as failed at its next
  reservation, not at the moment of the timeout.
- **Stopping has a deadline of its own.** Laravel Horizon's master waits
  for its supervisors as long as the longest supervisor `timeout`, and each
  supervisor waits for its workers with no limit unless `fast_termination`
  is on. `dartisan horizon` waits `HORIZON_SHUTDOWN_TIMEOUT`, then kills
  the workers still running and hands their jobs back at once.
  `HORIZON_FAST_TERMINATION` is read and does nothing.
- **Tags are not read from a job's models**: a job lists them in `tags`.
  `HorizonTags.model(user)` writes `User:42` for a model or a `ModelRef`.
- **The dashboard** has no batches, adds `retry-all` and `stream`, and
  never returns the hidden Context of a payload.
- **Commands.** `horizon:install`, `horizon:purge`, `horizon:listen` and
  `horizon:clear-metrics` do not exist; `horizon:prune` is an addition.
