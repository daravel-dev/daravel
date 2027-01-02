# Daravel benchmark harness

Numbers are measured, never claimed: the harness builds the servers AOT,
runs them on loopback and reports throughput and latency for each scenario.
Its load generator writes prepared requests to bare sockets and reads no
more of an answer than its status and its end (`lib/load_connection.dart`):
through `HttpClient` a request cost it several times what it costs the
faster servers, whose numbers were then partly the generator's.

```bash
cd bench
dart run bin/bench.dart                              # isolates 1 and 4, 10 s per scenario
dart run bin/bench.dart --duration=5 --isolates=1,4,8 --out=results.json
dart run bin/bench.dart --scenarios=1,5 --skip-build # only ping and throttle
dart run bin/bench.dart --compare=baseline.json      # exit 1 on a > 10% regression
```

Options: `--connections=64`, `--client-isolates=N` (load generator isolates,
default half the CPUs), `--threshold=0.10`, `--engine=native` (Daravel on
`daravel_native` instead of `dart:io`; the results then name the target
`daravel-native`).

## What runs

| Id | Scenario | Endpoint |
| :-- | :-- | :-- |
| 0 | plain `dart:io` reference | `GET /ping` on `bin/baseline.dart` |
| 1 | framework overhead | `GET /ping` (text) |
| 2 | JSON + one query | `GET /api/users/42` |
| 3 | validation + insert in a transaction | `POST /api/users` |
| 4 | eager loading (no N+1) | `GET /api/posts` with `author`, `comments` |
| 5 | rate limiter (coordinator) | `GET /api/throttled` |
| 6 | login (bcrypt cost 10 in the compute pool) | `POST /api/login` |
| 9 | Zone scope and facade microbenchmark | `server --micro` |
| 10 | startup to first `/up` (median and quartiles of 31 starts, after 5 that are not counted) and idle RSS | every isolate count |
| 11 | overload: scenario 2 under `--overload-connections` (512) against four servers: no limit, none set (what a server does by itself in production), `HTTP_MAX_IN_FLIGHT=--max-in-flight` (32), and `HTTP_MAX_QUEUE_DELAY=--max-queue-delay` (50 ms) added | `GET /api/users/42` |
| 12 | open loop: the capacity of scenario 2 is measured, then `--open-loop-factor` (1.5) times it is offered at a fixed rate to the same four servers, with up to `--overload-connections` | `GET /api/users/42` |
| 13 | large result set: 1 000 rows of a 40-column table (`wide_rows`), decoded and encoded as JSON per request (`?php=1` adds the `json_encode` rewrite) | `GET /api/wide` |

Scenarios 7 (5 MB multipart) and 8 (1 000 idle SSE connections) wait for
multipart and SSE support (Tier 2).

Scenario 11 reports goodput (successful requests per second), latency
percentiles of the successful requests, and `shed`, the share of attempts
refused with 503. The generator ignores `Retry-After` and asks again at
once, the worst case for the server: the same clients are refused over and
over (see `docs/guide/deployment.md#a-burst-and-a-storm`). On SQLite the
in-flight limit alone refuses nobody: scenario 2's handler does
synchronous work and has ended before the next ones have their turn, so
they wait, and the queue-delay limit is the one that counts it. On
PostgreSQL the handler waits for its reply, and who has a turn meanwhile
is refused. Every other server of `bench.dart` runs with
`HTTP_MAX_QUEUE_DELAY=0`, so the other scenarios measure it without load
shedding, as before 1.29.0 made 500 ms the production default, and with
`HTTP_MAX_CONCURRENCY=0`, without a handler limit. `--scenarios` ids match
exactly (`--scenarios=1` does not select 11).

Scenario 11 is a closed loop: each client sends its next request as soon as
one is answered, refusals included, so the number of waiting requests never
falls and shedding can only add the cost of its refusals. Scenario 12 is the
open loop that load shedding is for: requests arrive at a fixed rate,
whatever the server does, as from many independent users, and a refused
request is not retried. Its latency is counted from when each request was
due, so time spent waiting for a connection or behind a slow server counts
(no coordinated omission). The `open_loop_isolates_N` target compares p99
and goodput of the limited servers with the unlimited one.

Once all `--overload-connections` are busy, the requests that are due wait in
the generator, and the server sees no more of them than there are connections:
a line that is short enough to stay below a limit of half a second. `errors`
counts those that had no answer when the time was over, and there are some with
every server, since more is offered than one can answer. A storm that the server
itself has to stand takes a connection for each request; the tests hold that one
(`packages/daravel/test/http/transport_storm_test.dart`).

The database is SQLite (`build/bench.sqlite`, seeded with 1 000 users,
200 posts, 2 000 comments), or PostgreSQL, seeded the same way:

```bash
dart run bin/bench.dart --database='pgsql://user:secret@127.0.0.1:5432/bench?pool=4' 
  --scenarios=2,3,4,11 --isolates=1,4
```

`--database` takes a SQLite path or a `pgsql://`, `postgres://`,
`postgresql://`, `mysql://` or `mariadb://` URL (`--db-url` is the same).
Scenarios 2–4, 11 and 13 are the ones that query. When nothing answers at
that address the harness prints
`database scenarios skipped: nothing answers at host:port` and exits 0, so
the nightly workflow, which runs these four against a PostgreSQL service
container, does not fail when the database is missing.

## The storm

[`bench/storm/`](storm/README.md) asks another question: whether a server
compiled as in production stands when far too much arrives at once, its
database or Redis goes away, an isolate dies, or a release is swapped under
load. It checks promises and ends with an exit code.

## Reading the results

Absolute requests per second depend on the machine, and the load generator
shares it with the server. Each scenario is therefore also reported as
`relative_to_dartio`: its throughput divided by the plain `dart:io` server
measured in the same run with the same isolate count. `--compare` gates on
that ratio, which is what the nightly workflow (`.github/workflows/bench.yml`)
uses. To set the baseline, copy a nightly `results.json` artifact to
`bench/baseline.json` and commit it.

Internal targets (§10.2, not public promises) are printed at the end:
ping overhead ≤ 25% against `dart:io`, throttling adds ≤ 100 µs of service
time per request (measured as `1/rps` on one isolate, since latency percentiles
under concurrent load are mostly queueing), and four
isolates give ≥ 3× the ping throughput of one on a 4+ core machine.

### Sending values between isolates

`bin/isolate_payload.dart` measures the round trip of one JSON document
to another isolate and back as a `Map`, a `String`, a `Uint8List` and a
`TransferableTypedData`, and of the same rows as a `List` of objects of a
plain final class and of a `@pragma('vm:deeply-immutable')` class (an
immutable class graph). Measured on 2026-11-05 (Dart 3.13.4 AOT, Windows
x64; the two object rows are the range of three runs of
`dart build cli -t bin/isolate_payload.dart`):

| Payload | 1 KB | 85 KB | 888 KB |
| :-- | --: | --: | --: |
| `Map<String, Object?>` (copied by the sender) | 18 µs | 480 µs | 9 000 µs |
| `String` (shared between the isolates of a process) | 4 µs | 5 µs | 6 µs |
| `Uint8List` (copied) | 5 µs | 30 µs | 900 µs |
| `TransferableTypedData` (moved, then materialized) | 9 µs | 50 µs | 250 µs |
| `List` of plain objects (copied) | 5–6 µs | 108–113 µs | 1 420–1 870 µs |
| `List` of deeply-immutable objects (shared; only the list is copied) | 4–6 µs | 10–12 µs | 62–72 µs |

The `process` cache store sends values as JSON strings because of this;
`TransferableTypedData` pays off only for large binary data.
Typed coordinator messages are deeply-immutable classes
(`CoordinatorMessage`), so a batch of them is not copied either.

### Scout rerank

`bin/scout_rerank.dart` times the cosine `daravel_scout` uses for
`hybrid(rerank: true)`, scalar against `Float32x4`, over 1 000 candidates of
1 536 and 3 072 dimensions, and the whole rerank from each driver's vector
form. The numbers are in the
[`daravel_scout` README](../packages/daravel_scout/README.md#rerank).

### Scenario 13 and isolates

`bin/wide_profile.dart` splits scenario 13 into query, row decoding and
JSON encoding without HTTP. Measured on 2026-10-29 (Dart 3.13.4 AOT,
Linux container, 16 vCPU, MariaDB 12.3 on the same Docker network, pool 4):

| Run | Full query of 1 000 × 40 rows |
| :-- | --: |
| one isolate | 19 ms (`id` only: 1.7 ms; JSON encoding: 8 ms more) |
| four queries at once in one isolate | 89 ms |
| four isolates of one process in parallel | 81–90 ms each |
| four processes in parallel | 28 ms each |

Decoding a large result is CPU and allocation work in the isolate, and it
does not scale across the isolates of one process, while separate
processes do. The likely cause is that the worker isolates of one process
share a heap (an isolate group), so a garbage collection pauses all of
them; the run above logged 283 collections. A larger new generation helps a little
(`DART_VM_OPTIONS=--new_gen_semi_max_size=128`: 70–77 ms each). Run from
Windows against a database in WSL, the port relay adds about 80 ms per
query, so measure on Linux.

Most of the one-isolate time was Daravel's own row conversion, not
`mysql_dart`: `MySqlDriver.select` built three 40-entry maps per row and
parsed every DATETIME into a `DateTime` it then discarded. Reading each row
in one pass (daravel_mysql, unreleased) brought the driver-level time of
the full query from 21 ms to 10 ms (p50, same setup); `mysql_dart` itself
takes about 10 ms for the 788 KB result, of which UTF-8 decoding of the
40 000 fields is about 4.5 ms, and `package:postgres` takes about 33 ms
for the same rows.

`--processes=N` runs the Daravel server as N processes on consecutive ports
(`APP_PROCESSES`) and spreads the client isolates over them, for
endpoints that do not scale across isolates. On Windows with SQLite, one
isolate and 16 connections, scenario 13 went from 28 req/s with one process
to 46 req/s with two (2026-10-29):

```bash
dart run bin/bench.dart --scenarios=13 --isolates=1 --processes=2
```

### Horizon worker isolates and SQLite

`bin/horizon_isolates.dart` measures what `daravel_horizon`'s worker
isolates cost: start-up until every worker is ready, and the process's
resident memory, idle and under a backlog of 200 short jobs per worker, for
1, 4 and 8 workers. `BENCH_PG=<url>` queues on PostgreSQL instead of a
SQLite file. Measured on 2026-11-06 (Dart 3.13.4 AOT, Windows 11, 16 CPUs,
PostgreSQL 16 in Docker under WSL; the median of three runs):

| Workers | Spawn + boot (all ready) | RSS idle | RSS busy |
| --: | --: | --: | --: |
| none (the process alone) | | 20.5 MB | |
| 1 | 4 ms | 21.4 MB | 21.5 MB |
| 4 | 14 ms | 30.1 MB | 30.4 MB |
| 8 | 11 ms | 32.2 MB | 56.9 MB |

The workers share the process's heap (one isolate group), so these are the
whole process's numbers, not a worker's. A worker opens its database
connection at its first poll, after it reports ready.

```bash
dart build cli -t bin/horizon_isolates.dart -o build/horizon_isolates
BENCH_PG=postgres://user:pass@127.0.0.1:5432/db build/horizon_isolates/bundle/bin/horizon_isolates
```

On Windows with a SQLite file queue it twice ended in a native crash inside
`sqlite3.dll`. `bin/sqlite_isolates_repro.dart` reproduces the setup
without Daravel (8 isolates of one process on one WAL file), in four
variants for how an isolate ends:

```bash
dart run bin/sqlite_isolates_repro.dart a   # close() before the isolate ends
dart run bin/sqlite_isolates_repro.dart b   # no close(): finalizers only
dart run bin/sqlite_isolates_repro.dart c   # Isolate.kill while writing
dart run bin/sqlite_isolates_repro.dart d   # Isolate.exit with a statement open
```

The crash did not come back in 20 runs. Variant `c` shows the lasting
problem: an isolate killed while it holds a write transaction keeps the
file's write lock for the rest of the process, and every later write
fails with `database is locked`. Horizon therefore refuses to embed its
workers on SQLite, warns when it runs them standalone (`HORIZON_ALLOW_SQLITE`),
and exits with code 75 after such a kill, so the process manager starts a
fresh process.

### Media library uploads and conversions

`bin/medialibrary_bench.dart` measures `daravel_medialibrary` through its
own API (a model with three non-queued conversions, SQLite and the
`public` disk in a temporary directory) on a 24 MP JPEG and a 64 MiB file
it generates the same way every time:

| Id | Scenario |
| :-- | :-- |
| A | one 24 MP JPEG (6000 × 4000) added with three conversions: `fit(Fit.crop, 300, 200)`, `width(800)`, `width(1600)` |
| B | eight of those uploads at once (`B4`: with `MEDIA_MAX_CONCURRENT_CONVERSIONS=4` instead of 2) |
| C | a 64 MiB file that is not an image, to the local disk (`C1`: one upload per process, for the peak of a single upload) |
| D | a page of 20 models, `getFirstMediaUrl('cover', 'thumb')` on each, with the queries counted |
| E | `package:image` alone, called as the library calls it: decode, resize and encode of each conversion timed apart |
| F | libvips's command-line tools in a container, the same JPEG and outputs, as an external reference (`bench/vips/run.sh`, which builds and keeps the image `daravel-bench-vips:local`) |

Each scenario runs in processes of its own, so the peak RSS a process
reports (`ProcessInfo.maxRss`, the high-water mark of the whole process)
is that scenario's. `all` stops when less than 2 GiB of memory is
available.

```bash
cd bench
dart build cli -t bin/medialibrary_bench.dart -o build/medialibrary_bench
B=build/medialibrary_bench/bundle/bin/medialibrary_bench
$B generate --out=build/media-input
$B all --input=build/media-input --out=results/<date>-medialibrary/raw
bash vips/run.sh build/media-input results/<date>-medialibrary/raw
$B report --raw=results/<date>-medialibrary/raw
```

The baseline before any change to the library is in
[results/2026-12-12-medialibrary](results/2026-12-12-medialibrary/README.md).

## Server-sent event fan-out

`bin/sse_fanout.dart` measures the work of publishing a live view's state
to many open `Response.sse` streams, in process and without sockets: each
stream is `sseStream`, read to its end. Every tick publishes a four-event
state (a 4 KB leaderboard and a countdown that change every tick, players
every 5th and a phase every 15th) to N streams, in three ways: `naive`
sends every event to every stream, `changed` goes through an
`SseStateChannel` (only what changed, each frame encoded once) and
`channel` adds a 10-second throttle to the leaderboard.

```bash
dart run bin/sse_fanout.dart --connections=1800 --ticks=120
```

On one core of the shared VPS (JIT, `taskset -c 12`), per tick:

| Mode | ms | MB | KB per stream |
| :-- | --: | --: | --: |
| `naive` | 23.9 | 2.54 | 1.41 |
| `changed` | 0.80 | 1.88 | 1.05 |
| `channel` | 0.55 | 0.39 | 0.22 |

## CPU and memory per request in pull requests

`bin/perf_gate.dart` is not a throughput benchmark: it is the workload of
the performance gate of pull requests (`tool/perf_gate.dart`,
`.github/workflows/perf-gate.yml`). It boots a Chirper-like application and
sends it four routes that read and, where a database client is measured, two
that write (`POST /api/chirps`: validation, one row created, 201; `PUT
/api/chirps/7`: route model binding, one row updated by its key), while
Valgrind's Callgrind counts the instructions of the measured requests (`perf_gate/client_requests.c` switches the counting
on and off around them), or, with `--memory`, while it reads the counters of its
own heap. `--part` says what the application runs on:

| Part | Requests come | Database |
| --- | --- | --- |
| `sqlite` | through `Application.handle` | SQLite in memory |
| `pgsql`, `mysql` | the same | the framework's client, on a socket to a recorded server |
| `io` | on a socket, through `dart:io`; two routes | SQLite in memory |
| `native` | on a socket, through the native engine's released core | SQLite in memory |
| `native-pgsql`, `native-mysql` | the same as `native`; only the routes that write | as `pgsql`, `mysql` |

The recorded server and the HTTP client are processes of their own, which
Callgrind does not follow. Under it they wait 1 ms before each answer and
each request: how often an event loop looks for work before it sleeps depends on
how fast the other side is, and made two runs of the native engine differ by
up to 13%. With the wait ten runs differ by 0.2% at most.

With `io` and `native` one route comes a second time with a new connection for
each request (`connection: close`), so that taking and closing it count too. The
client waits between connecting and sending as well. On `dart:io` that was not
enough, two runs differed by a tenth: a new connection wakes several listeners,
and how often they ask for it in vain depends on which thread goes on first.
The gate runs `io` on one core and with Callgrind's `--fair-sched=yes`. Ten runs
of the same code then differed by 0.3%, and by 0.6% on the native engine, a
third of the limit. The parts with a database server beside the client got
worse that way (0.1% to 2.5%) and run as before.

The gate runs it on a pull request and on its base and fails a route that costs
more; see [CONTRIBUTING.md](../CONTRIBUTING.md#cpu-and-memory-per-request).
`dart run bin/perf_gate.dart --scale=0.1` runs it without Valgrind and
prints the time per request of each route.

### The recorded servers

`perf_gate/recordings/` holds what PostgreSQL 16 and MySQL 8.4 answered to the
statements of the workload, by the text of the statement;
`perf_gate/recorded_server.dart` answers from it. When the text of a statement
changes, the gate ends with "not in the recording of the performance gate" and
the statement. Record it from a real server, whose database is emptied
first:

```bash
docker run -d --name gate-pg -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=perf_gate -p 127.0.0.1:47294:5432 postgres:16
docker run -d --name gate-my -e MYSQL_ROOT_PASSWORD=secret -e MYSQL_DATABASE=perf_gate -p 127.0.0.1:47293:3306 mysql:8.4
cd bench
dart run bin/perf_gate.dart --part=pgsql --record=postgres://postgres:secret@127.0.0.1:47294/perf_gate
dart run bin/perf_gate.dart --part=mysql --record=mysql://root:secret@127.0.0.1:47293/perf_gate
```

The recorded server answers a statement the same way each time: the row that
`PUT /api/chirps/7` finds is the one from before the first update, and the route
gives it another text on each request, so that each request updates.

What was recorded before stays in the file, so that the base of the pull request
finds its own statements; remove it by hand when no base asks for it any more.

## Interop with Laravel's broadcasting

`bench/interop/run.sh` (Linux and Docker) runs `laravel-echo` and
`pusher-js` from npm against Daravel's Pusher protocol server, Laravel 12
broadcasting through Daravel, Daravel broadcasting through Laravel Reverb,
and Echo on one of two Daravel servers that share a database
(`REVERB_SCALING_ENABLED`); `ISOLATES=4` runs Daravel with four worker
isolates. It is a compatibility check, not a benchmark. The workflow
"Laravel interop" runs it once a week, with all the other scripts of that folder
but the capacity test, and for a pull request that changes one of them.

`bench/interop/redis.sh` puts Laravel 12 (predis) and Daravel
(`daravel_redis`) on one Redis: a cache lock taken by either is refused to
the other, with the same owner, and a cached number counts up from both.

`bench/interop/permission.sh` runs Laravel 12 with spatie/laravel-permission
6 and Daravel (`daravel_permission`) on one SQLite database: Spatie's own
migration creates the tables, and roles given by either are seen by the
other.

`bench/interop/by_chance.sh` lets chance choose the request: rules and their
input, queries of models and tables, and writes, each asked of a real Laravel
(`by_chance.php`) and of Daravel (`bin/by_chance.dart`) on one SQLite,
PostgreSQL or MySQL database. What differs is made as small as it can be and
printed with its seed: `SEED=` and `CASES=` choose the cases, `PARTS=` and
`DATABASES=` how much of it, and `CASE='{…}'` asks one again. What the guide
says is done otherwise is left out (`isFair` in `lib/chance_*.dart`).

`bench/interop/connections.sh` is the capacity test: it builds the interop
server AOT, opens `COUNT` (10 000) idle Pusher connections with
`bin/connections.dart`, all on one channel, and prints the server's RSS
idle and loaded and the time one event takes to reach every connection
(`ISOLATES=4` for four worker isolates). The client connects from
127.0.0.2 onwards, since one source address has only a few thousand local
ports on some systems (WSL). Results are in
[Broadcasting](../docs/guide/broadcasting.md#capacity).

## Against Laravel

`bench/laravel/compare.sh` (Linux and Docker) runs the same scenarios
against Laravel 12 on PHP 8.4 with OPcache, from `bench/laravel/Dockerfile`:

```bash
bash bench/laravel/compare.sh                       # 10 s per scenario, 4 workers
DURATION=20 WORKERS=8 SERVER_CPUS=0-7 CLIENT_CPUS=8-15 bash bench/laravel/compare.sh
```

- **Daravel**: the AOT build, with 1 and `WORKERS` isolates.
- **Laravel Octane** on FrankenPHP's worker mode (the application stays in
  memory between requests), with 1 and `WORKERS` workers.
- **Laravel classic**: FrankenPHP without worker mode, which boots the
  application for every request, as php-fpm does. It has no worker
  setting: it uses every core the servers have.
- **Laravel Go** and **Laravel Rust** (`CONTENDERS`, default
  `laravel-go,laravel-rust`; empty measures neither): Laravel's frameworks
  for those languages, both betas, from `bench/laravel-go/` and
  `bench/laravel-rust/`, with 1 and `WORKERS` workers. A worker is a
  thread that runs Go code (`GOMAXPROCS`) or a Tokio worker thread
  (`TOKIO_WORKER_THREADS`); neither framework has a setting of its own
  for it. Their versions are pinned in `app/go.mod` and `Cargo.lock`.

The endpoints of the two are written with each framework's own router,
models, validation, rate limiter, hashing and cache. Neither has a package
like Sanctum, so the token check of scenario 14 is application code on the
framework's guard interface, doing Sanctum's steps. Both keep their default
database pool, 10 connections for the process at any worker count.

The endpoints in `bench/laravel/overlay/` do what `lib/bench_app.dart`
does: the same routes, validation rules, queries and responses. Both use
one SQLite database, seeded by Daravel (Laravel reads its `$2y$` hashes as
they are), with the same settings (WAL, `busy_timeout` 5000,
`synchronous=NORMAL`). Laravel's configuration and routes are cached, as in
production. Every server runs on `SERVER_CPUS` and the load generator on
`CLIENT_CPUS`, so they never compete for a core.

Two differences favour Laravel: its rate limiter uses the `array` cache, so
each Octane worker counts on its own, where Daravel's limit is shared by
every isolate through the coordinator; and `/ping` is registered outside the
`web` middleware group (no session or CSRF), as Daravel's is.

`bench.dart --external=name:port` measures any server that is already
running, and `bin/laravel_report.dart <dir>` prints the table.
Each result also says how many cores the server kept busy
(`server_cores`: its CPU time over the time of the load, read from the
server's process for Daravel and from the container's cgroup for the
others, on Linux with cgroup v2). A server can use more cores than it has
workers: Daravel hashes passwords on isolates outside its request
isolates, Laravel Rust does on Tokio's blocking pool, and its SQLite
driver runs every pooled connection on a thread of its own.
Where they can be read, `client_cores` says the same of the load generator
and `client_limit` what it could use at most: a generator at its limit in
front of a server that has cores left measured itself, and the report puts a
`≥` before that number.

`CONNECTIONS=16,64,256` measures every scenario at each connection count,
and `WORKER_COUNTS=4` skips the one-worker runs. `DB=pgsql` starts a fresh
PostgreSQL container (`PG_IMAGE`, default `postgres:17`, port 18632, on the
servers' cores) and points both sides at it through `DB_URL`: Daravel with a
pool of 4 connections per isolate, Laravel with one connection per Octane
worker, or one per request in classic mode.

Laravel's settings (`APP_KEY`, the cache and session stores, the log
channel) are in `bench/laravel/env.sh`, which `compare.sh` and `public.sh`
pass to every Laravel PHP container as environment variables, not read
from an `.env` in the overlay: that file is git-ignored, so a fresh clone
or worktree had none and Octane stopped on boot (`MissingAppKeyException`).
The key is a throwaway one of the benchmark.
`compare.sh` stops with the server's log when a server never answers
`/up`. Besides port 18600, FrankenPHP takes its admin port, 2019 on the
loopback address: a second FrankenPHP on the same machine makes Octane
fail to start.


## Laravel's Chirper benchmark

Laravel's December 2026 post
[Laravel Rust: 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark)
measures one small JSON API ("Chirper") in several frameworks with k6 on
Laravel Cloud. `bench/chirper/` is that API written with Daravel, the way
`dartisan new --template=minimal` and `dartisan make:model` lay a project
out: `Author` and `Chirp` models with a `belongsTo`, an eager-loaded
`paginate(perPage: 50)` in Laravel's paginator JSON, route model binding
for `/api/v1/chirps/{chirp}`, and the post's two migrations (the tables,
then the same 10 authors and 200 chirps). It depends on the packages
published on pub.dev at exact versions (`pubspec.lock`), not on this
workspace, so it is not a workspace member and the workspace's
`dart analyze` leaves it out: run `dart pub get`, `dart analyze` and
`dart test` in its own directory. It registers the native engine
(`.withNativeEngine()`, `daravel_native`), and is otherwise what
`dartisan new` writes today.

`bench/chirper-run/` measures it on both engines, `daravel` (`dart:io`, the
default) and `daravel-native` (the same image with `DARAVEL_ENGINE=native`),
next to Laravel's PHP, Go and Rust apps, built from Laravel's repository at
the commit the post used.

Anybody can start it on a runner of GitHub's:
`.github/workflows/bench-chirper.yml`, by hand
(`gh workflow run bench-chirper.yml -f rounds="[1,2,3]"`). Each round is a job
of about three hours that runs all five apps on one machine; the last job
puts the rounds together, with the tables as its summary and the report,
`summary.json`, `environment.txt` and the files of every run as its artifact.
The runner is an Arm one with four cores: the app has one, and MySQL, the
proxy and k6 share the other three, where the run of 2026-12-13 gave each of
them two. A pull request that touches the benchmark gets a smoke run, a
minute of each app, which only shows that every image builds and every app
answers.

On a machine of your own:

```bash
export WORK=/tmp/chirper OUT=/tmp/chirper/out
bash bench/chirper-run/build.sh                    # the four images
SMOKE=1 bash bench/chirper-run/run.sh              # a minute of each app
bash bench/chirper-run/run.sh                      # about 7 hours
bash bench/chirper-run/environment.sh > environment.txt
(cd bench && dart run bin/chirper_summary.dart "$OUT" --json=summary.json)
bash bench/chirper-run/publish.sh "$OUT" /tmp/chirper/result   # without the samples
```

- `fetch.sh` downloads Laravel's repository at that commit and checks
  every file it uses against `upstream.sha256`. That repository has no
  licence, so none of its files (the apps, `k6/benchmark.js`) are kept
  here, only their paths and SHA-256 sums; the Dockerfiles and entrypoints
  here are ours, and run the post's build, deploy and start commands with
  the settings of its README (`OCTANE_WORKERS=4`, `DB_MAX_CONNECTIONS` 40
  for Go and 20 for Rust).
- `run.sh` gives each run a fresh MySQL 8.4, the app with its migrations,
  a fresh Caddy in front of it that gzips every response and adds
  `Vary: Accept-Encoding` (Cloud's edge does that, and the k6 preflight
  requires it), and k6 v2.3.0 running the post's script unmodified, with
  the flags of its `run.sh`. Every container has cores of its own
  (`APP_CPUS`, `DB_CPUS`, `PROXY_CPUS`, `K6_CPUS`): the app one core and
  4 GiB, as on Cloud. Each round runs every app on the ramp profile (1 to
  2 000 requests per second over 20 minutes), then every app on the steady
  one (50 per second for 5 minutes); `ROUNDS` (3), each beginning with
  another app (`ROUND_OFFSET`). The cgroups of the app, MySQL, the proxy and
  k6 are read every second for CPU and memory. `daravel-native` counts only
  if its server has loaded the native library.
- Every image is pinned by the digest of its multi-platform index, so x64
  and arm64 build from the same pins.
- `bin/chirper_summary.dart` computes the post's numbers from k6's samples
  (the method of the upstream README, tested in
  `test/chirper_summary_test.dart`): for the ramp, the full 10-second window
  without an HTTP failure that has the most successful requests; for the
  steady run, the full window with the most; p50, p95 and p99 of that
  window; the highest CPU and memory of the run. A table of what the app,
  MySQL, the proxy and k6 used in that window says which of them was the
  limit. Daravel's version is the one `bench/chirper/pubspec.lock` pins.

Daravel runs with its defaults for one core: one HTTP isolate
(`APP_ISOLATES` is `auto`: one for each processor the container may use), a
pool of 10 MySQL connections for it (`DB_POOL_SIZE`), load shedding at
500 ms (`HTTP_MAX_QUEUE_DELAY` in production, so an overloaded server
answers some requests `503`), and the settings of the `Dockerfile` that
`dartisan new` writes.

The published result is that of 2026-12-31, Daravel 1.36.2 on both engines, run
by the workflow on three of GitHub's Arm runners:
[results/2026-12-31-chirper](results/2026-12-31-chirper/report.md). Median of
the three: on the ramp Daravel, Laravel Go and Laravel Rust reached the
profile's end at about 2 000 requests a second, with the app's core busy to 21%
(Daravel, native engine), 28% (Daravel, `dart:io`), 38% (Laravel Rust) and 59%
(Laravel Go), and a p99 of 10 to 15 ms; Laravel PHP held 188 (p99 1 512 ms). At
50 a second the p99 was 2 ms for Daravel on both engines and for Laravel Rust,
3 ms for Laravel Go and 22 ms for Laravel PHP. One of the three machines had an
older processor (Neoverse-N2, the others Neoverse-V3): there Laravel Go and
Laravel Rust came to the end of their core at 1 703 and 1 808 requests a second,
and Daravel held 1 983 (`dart:io`) and 1 993 (native engine). MySQL, the proxy
and k6 share three cores, of which they used about two on the ramp, and nearly
all three on the older processor.

The older run, of 2026-12-13, is of Daravel 1.28.2 on `dart:io`:
[results/2026-12-13-chirper](results/2026-12-13-chirper/report.md). It has
what differs from the post (one machine with pinned cores instead of Laravel
Cloud, the shared proxy, no TLS, the load generator on the same machine) and
the post's Cloud numbers beside its own as context. Load shedding was off by
default in that version. Of 2026-12-13, Daravel 1.28.2, median of three runs
on one core: on the ramp, Daravel's best window without a failure held 259
requests a second (p99 20 ms), Laravel PHP's 156 (p99 1 290 ms), and Laravel
Go and Rust reached the profile's end at about 2 000; at 50 a second the p99
was 35 ms for Daravel, 42 ms for Laravel PHP and 7 and 5 ms for Laravel Go
and Rust. They say nothing about the present version.

## The coordinator: ceiling, census and saturation

Measured on 2026-11-10 on one machine: Intel i7-10875H (8 cores, 16
threads) under WSL 2 (Linux 6.18.58), Docker, servers pinned to cores 0-3
and the load generators to 4-11. Daravel 1.27 from this branch, AOT, Dart
3.13.7 (the `dart:stable` image of that day; the repository pins 3.13.4 in
`.fvmrc`); Laravel 12.71.0, Octane 2.23.0 on FrankenPHP 1.13.3, PHP 8.4.27
with OPcache, Sanctum 4.3.3; PostgreSQL 17.11, Redis 7.4.10. One machine,
loopback, three scenarios: these are not general claims.

### Daravel and Laravel, with the coordinator in the path

Scenario 14 (`token + rate limit + cache`): a Sanctum-style bearer token,
a rate limit, and a cached read. `CACHE_VARIANT=redis` puts the cache and
the limiter of both sides on one Redis; `DB=pgsql` puts both on one
PostgreSQL. Every request of scenarios 5 and 14 counts against one
limiter key (one address, one user). On Redis the limiters of Laravel Go
and Laravel Rust read the bucket, swap it, and wait after a lost swap, so
that one key holds them back whatever the workers: near 6 to 7 thousand
req/s on the rate limited route (scenario 5) and 3 to 5 thousand in
scenario 14 (two-second runs); Laravel PHP and Daravel increment a counter. Median of three runs, each started with a 1-minute load under
2 (1.89 to 1.95), errors 0 throughout, with the lowest and highest run:

| 4 workers, `pgsql` + `redis` | Daravel | Octane | classic | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: |
| `GET /ping` | 11 005 req/s [10 498–11 401], p99 13.7 ms | 1 948 [1 835–1 998], p99 44.8 ms | 784 [783–784], p99 115.7 ms | 5.6× |
| rate limited | 7 424 [7 362–7 480], p99 18.2 ms | 763 [714–769], p99 98.9 ms | 510 [506–511], p99 154.6 ms | 9.7× |
| token + rate limit + cache | 2 078 [1 959–2 119], p99 49.8 ms | 377 [370–383], p99 192.9 ms | 174 [170–176], p99 420.5 ms | 5.5× |

With one worker: 5 596 vs 738 req/s (7.6×), 4 578 vs 251 (18.2×) and
1 091 vs 127 (8.6×).

- **`last_used_at`.** Sanctum saves `personal_access_tokens.last_used_at` on
  every authenticated request (`config('sanctum.last_used_at', true)`), and
  Eloquent sends the `UPDATE` only when the time differs to the second
  from the row it read: 300 requests one after another in 2.3 s wrote the
  benchmark's one token 4 times (Sanctum 4.5.0). Daravel writes it when
  the row has no time yet or its time is a minute or more old. That is a difference in
  behaviour. Requests that read the row at the same moment each write it:
  in a run of scenario 14 of about four seconds, 64 connections, PostgreSQL,
  the row was written 5 times by Octane with one worker and 19 times with
  four, 126 to 145 times by Laravel Go, 235 to 240 times by Laravel Rust,
  and 48 times by Daravel at the start, then not again.
  With `SANCTUM_LAST_USED_AT=false` Laravel barely changes (Octane
  372 req/s, classic 168), so the write is not what limits it here.
  In that variant two cells spread more than 10 % over the three runs:
  Octane's token scenario with one worker (17.7 %) and Daravel's rate
  limited route with one worker (17.7 %).
- **SQLite against PostgreSQL.** On SQLite (`CACHE_VARIANT=redis`, three
  runs) Daravel's scenario 14 reaches 4 009 req/s with 4 isolates (Octane
  523); on PostgreSQL it is 2 078. The difference is the token query to
  PostgreSQL, with a pool of 4 connections per isolate (`PG_POOL`); ping
  and the rate limit barely change. It is not a regression. An explainer,
  not a headline (one run each): a pool of 8 gives 2 162 req/s against
  1 957 with 4, about 10 % more, so the pool is not the main limit; the
  query's latency is.
- **The `process` cache.** With Daravel's `process` store (shared by its
  isolates through the coordinator) against Laravel's `array` store (one
  per worker), SQLite, 4 workers, three runs: ping 10 733 req/s against
  Octane 1 904 (5.6×), rate limited 10 311 against 1 458 (7.1×), token +
  rate limit + cache 5 103 against 952 (5.4×). Three Laravel cells spread
  more than 10 % over the runs (classic token 16.1 %, Octane rate limited
  16.5 %, classic rate limited 11.2 %).
- **Runs left out.** Three SQLite runs fell about 4× on both sides at once
  while the Windows host compiled and generated docs (the VM shares its
  cores) and were redone. Two runs overlapped short work on the host and
  were kept, as their numbers match the others: `redis-1b` (a docs
  generation as it started) and `process-1b` (an analysis of two files).

### Coordinator messages per request (census)

`bin/coordinator_census.dart` reads the coordinator's message counters
(`coordinator_call_duration_seconds_count`) before and after 20 000
requests on 4 isolates; identical in three runs:

| Scenario | Messages per request |
| :-- | --: |
| `GET /ping`-like JSON route (2) | 0 |
| rate limited (5) | 0.063 (rate limiter leases) |
| token + rate limit + `process` cache (14) | 1.063 (1.0 the cache read) |
| the same with a JWT guard | 2.06 (1.0 more for the denylist) |
| metrics | 0.0015 |

### The coordinator's ceiling

`bin/coordinator_ceiling.dart` (AOT, `dart build cli`) drives one
coordinator from 1, 4, 8 and 16 client isolates, 16 calls in flight each,
5 s per point. Median of three runs, thousands of operations per second:

| Operation | 1 | 4 | 8 | 16 |
| :-- | --: | --: | --: | --: |
| rate limit attempt (no lease) | 184 | 90 | 47 | 34 |
| `process` cache get | 168 | 88 | 43 | 31 |
| broadcast publish | 171 | 101 | 50 | 39 |
| a service that does nothing (`noop`) | 224 | 99 | 56 | 43 |
| one-way messages (`send`) | 1 629 | 434 | 365 | 800 |

Throughput falls as senders are added, and the empty service falls as the
rate limiter does: the cost is the round trip between isolates (the reply
to another port and waking its isolate), not the service. At 8 senders
there is no oversubscription of the 8 physical cores, and it has fallen
already. One-way messages cost far less. Leases stay exact: limits of 60,
1 000 and 10 000 per minute from 4 and 16 isolates never allowed one
attempt over the limit, at no more than 0.0006 coordinator messages per
decision.

**Saturation.** A rate limit attempt alone answers in p99 88-107 µs; while
16 isolates publish broadcasts as fast as they can (about 44 000 a second)
its p99 is 32.5-35.7 ms. Priorities in the coordinator (K1) leave it about
the same (29.5-32.5 ms): the waiting happens in the coordinator's port,
before any priority applies, so the pressure has to be held back at the
senders (K1b).

## Public run

`bench/public.sh` (Linux and Docker) produces the numbers meant for
publication. Run it on a machine that does nothing else, preferably with
dedicated vCPUs:

```bash
bash bench/public.sh                                   # well over an hour
RUNS=1 DURATION=3 CURVE=16,64 bash bench/public.sh     # a quick dry run
```

1. It records the machine and the versions (`environment.txt`: CPU model,
   cores and threads per core, memory, virtualisation, CPU governor,
   kernel, Docker, the Dart image digest, PHP, FrankenPHP, Laravel, Octane,
   Laravel Go, Laravel Rust, PostgreSQL, oha, the commit, the load before
   the run).
2. It runs `compare.sh` `RUNS` times (5) at 64 connections. The report
   gives the median and the lowest and highest value of each scenario, so a
   noisy run shows as spread. Each run starts with the next server
   (`ROTATE`), and each server finds the database made anew. Daravel on
   `dart:io` is measured once more before all others and after them
   (`CONTROL`): the report's "Noise" says how far those two differ, and
   what two servers differ by less than that says nothing.
3. It repeats the database scenarios (`PG_SCENARIOS`, 2 to 4, 11 and 12) on
   PostgreSQL, `RUNS` times as well; `PG_SCENARIOS=` skips them.
4. It runs scenarios 11 (closed loop) and 12 (open loop) on Daravel `RUNS`
   times: `OVERLOAD_CONNECTIONS` (512) against no limit, `MAX_IN_FLIGHT`
   (32) and `MAX_QUEUE_DELAY` (50 ms) added.
5. It measures a saturation curve: `CURVE_SCENARIOS` (1 and 2) at `CURVE`
   connections (16, 64, 256, 1024) for Daravel, Octane, classic and the
   contenders with `WORKERS` workers, and dart:io as the reference for
   `/ping`.
6. It cross-checks the harness with [oha](https://github.com/hatoo/oha)
   (pinned, checksum verified), a load generator written in Rust, against
   Daravel (`bench.dart --serve`), Octane and the contenders on the GET
   scenarios 1, 2 and 4.
7. `bin/public_report.dart` writes `report.md` and `summary.json`.

Everything lands in `bench/results/<date>-<host>/` with the raw JSON of
every run, so a published number can be traced to its measurements.
By default the servers get `WORKERS` physical cores, one thread of each,
and the load generators every thread of the other cores (`SERVER_CPUS`,
`CLIENT_CPUS`), so `WORKERS` workers have as many cores as workers
whatever a server runs outside them. The machine needs more physical cores
than `WORKERS`.

Daravel is measured on each of `ENGINES` (`io,native`), and with
`BEFORE=v1.27.15` that tag of this repository as well, built from it and
served by its own harness on a database of its own, under the same load as
every other server: what changed since then, on one machine and in one run.

`.github/workflows/bench-public.yml` runs the script on a runner of GitHub's
on the first of each month and by hand (`gh workflow run bench-public.yml
-f before=v1.27.15`); the report is the job's summary. A pull request that
touches the comparison gets its shortest run, which only shows that every
image builds and every server answers.

Startup is measured by polling `/up`. On Windows a refused connection takes
about 0.5 s to report, so startup numbers there are dominated by the poll and
are not comparable with Linux.
