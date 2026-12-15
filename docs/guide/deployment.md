# Deployment

## Ahead-of-Time (AOT) Native Bundle Concept & Architecture

Daravel is built from the ground up to eliminate dependency on heavy runtime interpreters such as PHP-FPM or Node.js. Through native **Ahead-of-Time (AOT)** compilation, the entire application codebase—including routing, middleware pipelines, Eloquent-grade ORM, and database drivers—is compiled to machine code and delivered as **one self-contained bundle (a folder), with no Dart SDK or runtime on the server**. Copy the folder as a whole and start `bin/server`:

```
 ┌────────────────────────────────────────────────────────────────────────────────────────┐
 │                      DARAVEL AOT NATIVE BUNDLE COMPILATION PIPELINE                    │
 └────────────────────────────────────────────────────────────────────────────────────────┘
    Project Source Code                 Tree-Shaking & AOT                   Final Artifact
  ┌─────────────────────┐              ┌────────────────────┐          ┌─────────────────────┐
  │ • routes/           │              │  dart build cli    │          │  build/server/bundle│
  │ • app/models/       │ ───────────▶ │  (dartisan build)  │ ───────▶ │  • bin/server       │
  │ • app/controllers/  │              │  Native Machine    │          │  • lib/             │
  │ • kernel & packages │              │  Zero Reflection   │          │  (one folder, ~14MB)│
  └─────────────────────┘              └────────────────────┘          └─────────────────────┘
```

What the folder holds depends on the system that builds it. On a Linux host,
`dart build cli` splits the program in two:

| File | What it is |
| :-- | :-- |
| `bin/server` | The launcher: the Dart SDK's AOT runtime |
| `lib/libdartaotserver.so` | The compiled application |
| `lib/libsqlite3.so` | SQLite, left out by `build --no-sqlite` |

`build --with-cli` adds `bin/dartisan` and its compiled program,
`lib/libdartaotdartisan.so`, to the same folder.

On a macOS or Windows host, `bin/server` (`bin/server.exe` on Windows) holds
the runtime and the compiled application together, and `lib/` holds only
native libraries such as SQLite. The same goes for a Linux bundle
cross-compiled on one of them ([below](#build-on-one-os-run-on-another)). In
every case the files find each other by their places in the folder, so copy
the whole folder, never `bin/server` alone. For a new project
(`dartisan new`, `api` template) the Linux bundle is about 14 MB: 5.5 MB of
launcher, 6.4 MB of compiled application, 1.7 MB of SQLite.

On Linux the bundle needs glibc: 2.34 or newer for the bundled SQLite
(Debian 12, Ubuntu 22.04, RHEL 9 and later; `debian:bookworm-slim`,
distroless `cc-debian12`), 2.18 for the launcher alone (`--no-sqlite`). An
image without glibc, such as plain Alpine, does not run it.
`libcrypt.so.1` (libxcrypt) is optional: where it is installed, bcrypt runs
in it, and elsewhere in Dart.

### Why an AOT Bundle is a Game Changer:

1. **No SDK or Runtime on the Host:**
   Production servers do not need the Dart SDK, runtime interpreters, or massive dependency folders like `vendor/` or `node_modules/`. The bundle runs as it is on a Linux host with glibc 2.34 or newer.
2. **Fast Cold Starts (*about 14 ms to the first response*):**
   Without per-request bootstrapping penalties (PHP) or V8 engine startup times (Node.js), Daravel executes compiled machine code immediately. This is ideal for serverless autoscaling platforms like **Google Cloud Run, AWS Fargate, and Kubernetes KEDA** that scale to zero.
3. **Slim Container Images:**
   Daravel runs inside minimal *Distroless* or *Debian Slim* images: with `dartisan build --docker --distroless`, a new project's image is about 84 MB ([Docker](#docker)), with no interpreter, extensions or `vendor/` to ship as a PHP-FPM image does, which shortens CI/CD transfers and lowers container registry costs.
4. **Closed-World & Tree-Shaking Optimizations:**
   The AOT compiler automatically discards (*dead-code elimination*) all unused functions and classes not reachable from `main()`, yielding a lean, hardened program with reduced attack surface.

---

## End-to-End Guide: From Build to Production Deployment

```
  ┌────────────────┐     ┌────────────────┐     ┌────────────────┐     ┌────────────────┐
  │ 1. PREPARATION │ ──> │ 2. COMPILATION │ ──> │ 3. DEPLOYMENT  │ ──> │ 4. OPERATIONS  │
  │  • doctor      │     │  • native AOT  │     │  • Cloud Run   │     │  • health probe│
  │  • env:encrypt │     │  • Docker      │     │  • VPS/systemd │     │  • maintenance │
  └────────────────┘     └────────────────┘     └────────────────┘     └────────────────┘
```

---

## 1. Pre-Build Preparation & Production Audit

Before building the bundle, verify configuration integrity and security:

```bash
# 1. Run production readiness audit
dart run bin/dartisan.dart doctor --production

# 2. Encrypt environment variables for safe Git commits
dart run bin/dartisan.dart env:encrypt --env=production
```

`dartisan doctor --production` requires `APP_ENV=production` and checks database connectivity, the application key (`APP_KEY`), password hashing (`HASH_VERIFY`, `BCRYPT_ROUNDS`), that `/metrics` is protected and that the queue connection is not `sync`; see [Configuration](configuration.md). With `withSession()` and an `https` `APP_URL`, a session cookie that is not Secure (`SESSION_SECURE_COOKIE` not `true`, which `dartisan install session` writes as `false`) is a warning, so `doctor --production` fails until `SESSION_SECURE_COOKIE=true`.

---

## 2. Native Bundle Compilation

Daravel provides integrated build tooling via `dartisan build`:

```bash
dart run bin/dartisan.dart build             # → Generates build/server/bundle
dart run bin/dartisan.dart build --with-cli  # Also bundles bin/dartisan
```

`dartisan build` runs `dart build cli`, which compiles AOT and runs build
hooks: SQLite is downloaded (hash-verified) and placed in `bundle/lib/`.
Copy the whole `bundle/` directory to the server and start `bin/server`.
(`dart compile exe` cannot be used: it refuses packages with build hooks.)

An application on PostgreSQL or MySQL does not need the SQLite library in
its bundle:

```bash
dart run bin/dartisan.dart build --no-sqlite   # no SQLite library in bundle/lib/ (about 1.7 MB smaller)
```

`--no-sqlite` sets `package:sqlite3`'s `source: system` build option only for
the build (in the workspace root's pubspec for a workspace member) and puts
the file back afterwards, so `dart run` and `dart test` keep the bundled
SQLite that tests usually rely on. It refuses when `DB_CONNECTION` is
`sqlite` (`--force` builds anyway, for servers that have `libsqlite3`); a
server that then opens SQLite without the library gets an error that says
so.

### Build time and memory

`dartisan build` compiles the whole application ahead of time; on a laptop
it takes one to three minutes. On WSL2 with the project on a Windows bind
mount (`/mnt/d/...`) it has been measured at eleven minutes, most of it
file access: keep the checkout on the Linux filesystem (or build in CI, or
in the container's own filesystem) and the time comes back down. The
bundle is about 15 MB.

Size production from the binary, not from the development server:
`dartisan serve --watch` keeps the analyzer and a JIT VM in memory (about
1 GB on a mid-sized application), while the AOT binary idles at about
15 MB and stays in the low hundreds of megabytes under load with several
isolates (115 MB with one, about 330 MB with eight, on the same
application).

### Build on one OS, run on another

`--target-os` and `--target-arch` build a bundle for another machine, for
example a Linux server from a Windows laptop:

```bash
dart run bin/dartisan.dart build --target-os=linux                    # Linux x64 from Windows x64
dart run bin/dartisan.dart build --target-os=linux --target-arch=arm64
dart run bin/dartisan.dart build --target-os=linux --no-sqlite --force  # PostgreSQL/MySQL: no SQLite download
```

Both options go to `dart build cli`, which compiles for the target and runs
the build hooks for it: the bundled SQLite is the target's prebuilt
(`libsqlite3.so` for Linux), and the executable is `bin/server`, with
`.exe` only for Windows. The Dart SDK cross-compiles to Linux only
(x64, arm64): a macOS or Windows bundle is built on that system.

Measured with the starter on Windows x64 (Dart 3.13.4, build hooks already
cached):

| Command | Bundle | Build time |
| :-- | :-- | :-- |
| `build` (host, Windows x64) | `server.exe` 10.5 MB + `sqlite3.dll` 1.6 MB | about 45 s |
| `build --target-os=linux` | ELF x86-64 `server` 10.9 MB + `libsqlite3.so` 1.7 MB | about 20 s |
| `build --target-os=linux --target-arch=arm64` | ELF arm64 `server` 10.6 MB + `libsqlite3.so` 1.8 MB | about 25 s |
| `build --target-os=linux --no-sqlite --force` | ELF x86-64 `server` 10.9 MB | about 40 s, including `dart run` of `dartisan` |
| `build --target-os=macos` | refused by the SDK: cross-compiling targets Linux only | |

The Linux x64 bundles ran on WSL (Ubuntu 22.04), and CI builds the
`--no-sqlite` bundle on Windows and smoke-tests it on Linux. A
`--no-sqlite` bundle that opens SQLite needs `libsqlite3.so` on the server
(Debian/Ubuntu: `libsqlite3-dev`, or a `libsqlite3.so` link to
`libsqlite3.so.0`).

If a build stops with "Hash of downloaded file libsqlite3...", the SQLite
download from GitHub failed: `package:sqlite3` 3.8.0 does not check the
HTTP status, so an error response shows up as a wrong hash. `dartisan
build` says so; run it again, or build with `--no-sqlite --force` when the
application uses PostgreSQL or MySQL.

## Docker

`dartisan build --docker` writes a multi-stage `Dockerfile` (Dart SDK
builder, `debian:bookworm-slim` runtime, non-root user, no system SQLite
needed) and `.dockerignore`. The `api` template also ships
`docker-compose.yml` with PostgreSQL 16. The reference app in this repository ships the same
runtime stage in `apps/daravel_starter/Dockerfile`, built from the repository
root (`docker build -f apps/daravel_starter/Dockerfile .`) because it is part
of the pub workspace.

`dartisan build --docker --distroless` writes the same build stage with a
[distroless](https://github.com/GoogleContainerTools/distroless) runtime
(`gcr.io/distroless/cc-debian12:nonroot`): glibc and CA certificates, no
shell, no package manager, the `nonroot` user. A new project's image is
about 84 MB. With no shell, commands run as
`docker exec <container> /app/bin/dartisan migrate --force`.

Every connection holds an open file, and Docker's default limit of open
files can be as low as 1024 (it is the daemon's). Raise it when a server
takes more than a few hundred connections at once:
`docker run --ulimit nofile=65536:65536`, or in Compose:

```yaml
services:
  app:
    ulimits:
      nofile: { soft: 65536, hard: 65536 }
```

## Ports and container platforms

The server listens on `APP_HOST:APP_PORT` (`127.0.0.1:8000` by default). On
Cloud Run, Railway, Render, Fly.io and similar platforms, which inject a
`PORT` variable, Daravel uses that port when `APP_PORT` is not set and then
binds `0.0.0.0` so the platform can reach it; the generated `Dockerfile` sets
`PORT=8080` as a default the platform can override. `SIGTERM` drains
in-flight requests within `SHUTDOWN_TIMEOUT`.

## Concurrency

`APP_ISOLATES=N` (or `serve --isolates=N`) starts a supervisor and N worker
isolates sharing one port. Per-process state (rate limits, the `process`
cache store, locks, metrics) goes through the coordinator. Start with one
isolate per vCPU, within
[what the VM runs at the same time](#isolates-that-run-at-the-same-time),
and measure (see [Performance](performance.md)).
SQLite `:memory:` cannot be shared between isolates. SQLite is for
development, tests and single-isolate deployments; use PostgreSQL for
production with `APP_ISOLATES` greater than 1
([why](database.md#sqlite-or-postgresql)). Sizing isolates, connections and
limits is in [Operations](operations.md).

The server starts serving once every worker is ready. A worker that
reports an error, exits, or is not ready within 30 seconds fails the
start, and the workers already ready are stopped. A worker that exits
unexpectedly later is started again after 1 second, then after 2, 4 and
8 seconds as such exits add up within one minute. The fifth unexpected
exit within a minute is a crash loop: the server shuts down, and
`Application.serveWith` returns exit code 1, which the generated
`bin/server.dart` sets as the exit code of the process.

### Isolates that run at the same time

The isolates of one process are one group for the Dart VM: the main
isolate, the HTTP isolates, the hashing isolates, the workers of
`Concurrency.run`, the embedded queue worker, scheduler and workers, and
the isolates the application spawns itself. The VM runs a fixed number of
them at the same time: **16 with its default flags**, the main isolate
among them. One more isolate that has work to do waits for one of the
others, also when cores are idle. An isolate inside a blocking native call
(FFI) counts as running for as long as the call lasts.

Measured on Dart 3.14 on 64-bit Linux, compiled and under `dart run`,
with the program of
[issue #574](https://github.com/daravel-dev/daravel/issues/574): beside 15
isolates that each sit in a native call of 450 ms, a 20 ms timer of the
main isolate fires on time (0.1 ms late); beside 16 of them it fires
120 ms late, every time. The issue has the same edge for a compiled
program on Windows: 12 ms late beside 15, 136 ms beside 16.

What can be busy at once in one server process:

| Isolates | How many |
| :-- | :-- |
| HTTP | `APP_ISOLATES`; with more than one, the main isolate next to them |
| Hashing | up to `HASH_CONCURRENCY` for **each** HTTP isolate: every isolate has a pool of its own. Unset, what the number leaves (below) |
| `Concurrency.run` | up to `Concurrency.maxWorkers` (the smaller of the processors and 4) for each isolate that calls it |
| Embedded | one for `--embed-queue`, one for `--embed-scheduler`, one for each `--embed-worker` |
| The application's own | every isolate it spawns |

With `APP_ISOLATES=8` on eight cores and nothing else set, that is
1 + 8 × (1 + 1 + 4) = 49 (with `HASH_CONCURRENCY=8`, 105).
`dartisan doctor` shows a note, and `serve` logs a warning at its start in
production, when the count is more than the VM runs at a time. Both count
the HTTP isolates with the hashing isolates and `Concurrency` workers of
each, the main isolate and the embedded isolates; they cannot count what
an embedded isolate or the application starts itself.

Unset or `0`, `HASH_CONCURRENCY` is what the number leaves for each HTTP
isolate once the HTTP isolates, the main isolate next to several of them,
the embedded isolates and the `Concurrency` workers of each HTTP isolate
are counted: at most one per processor, and at least 1. With the default
flags and four `Concurrency` workers that is 11 for one HTTP isolate (on
eleven processors or more), 2 for each of two, and 1 for each of three or
more; with `DART_VM_OPTIONS=--new_gen_semi_max_size=64` (32 at a time),
27, 10 and 5. Before 1.28.0 the default was one per processor: from 16
processors on, the hashes of one HTTP isolate alone could fill the
number, and in a burst of logins the HTTP isolates and the main isolate
stopped answering until one of the hashes ended, while cores were idle.
`HASH_CONCURRENCY=<processors>` keeps that number.

Measured on a 48-core Linux host, a compiled server pinned to 16 of its
cores, under 64 connections of failed logins (a bcrypt check of cost 12
each) and 4 asking `/up` at the same time, two runs of 10 s each: with one
HTTP isolate, one per processor (48) answered `/up` with a p99 of 123 to
125 ms and 80 logins a second; the default (11), 0.5 ms and 56 logins a
second. With two HTTP isolates, 126 ms and 81 logins a second; the default
(2 each), 0.3 to 0.4 ms and 20 logins a second. With
`DART_VM_OPTIONS=--new_gen_semi_max_size=64` the default (27; 10 each)
gave, in one run, 4.0 and 3.7 ms and 78 and 76 logins a second: more
hashes at once, with the HTTP isolates still answering, take a larger
number or processes. With two HTTP isolates or more, the default leaves
room for the `Concurrency` workers of each, for an application that calls
`Concurrency.run` during a burst of logins; there, a larger
`--new_gen_semi_max_size` in `DART_VM_OPTIONS` (64 gave it back for two
HTTP isolates on 16 cores; more HTTP isolates or cores need more) is the
way to get the login throughput back without the stalls, rather than a
higher `HASH_CONCURRENCY`.

To stay within the number:

- Lower `HASH_CONCURRENCY` if it is set. N HTTP isolates hash up to
  N × `HASH_CONCURRENCY` passwords at once: with `APP_ISOLATES=8` on eight
  cores, `HASH_CONCURRENCY=1` already puts a hash on every core.
- Run processes instead of more isolates
  ([`APP_PROCESSES`](#several-processes), or replicas): every process has
  the number to itself.
- Raise the number. With `--new_gen_semi_max_size=<megabytes>` the VM runs
  half that many isolates at a time (measured: 16 → 8, 32 → 16, 64 → 32,
  128 → 64; without the flag it behaves as with 32). A compiled server
  takes the flag from `DART_VM_OPTIONS` in the environment of its process,
  a list separated by commas and nothing else
  (`DART_VM_OPTIONS=--new_gen_semi_max_size=64`): after a piece that
  begins with a space the VM reads no flag, and a value with a space
  behind it is ignored. The VM does not read
  `.env`, and under `dart run` the flag is given to `dart` itself
  (`dart --new_gen_semi_max_size=64 run bin/server.dart`). The flag is the
  largest size of each half of the new generation, so the process may
  also use more memory.
- Keep blocking native calls (a synchronous C library) in a few isolates
  rather than in one isolate per call in flight.

### Several processes

Isolates share one heap, so an endpoint that allocates a lot per request
(a thousand wide rows decoded and encoded as JSON) gains little from more
isolates: measured, four isolates stayed at the throughput of one while
four processes gave 2.6×. `APP_PROCESSES=N` (or `serve --processes=N`)
runs N server processes on consecutive ports, `APP_PORT` to
`APP_PORT + N - 1`, restarts one that exits and stops them together on
`SIGTERM`; it prints the nginx `upstream` block to put in front of them
(Caddy: `reverse_proxy` with the same addresses). Each process keeps its
own `process` cache store, rate limits and locks, so the server refuses to
start until `CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE`
point at `database` or Redis (`APP_PROCESSES_ALLOW_UNSHARED_STATE=true`
accepts per-process state). Combine with `APP_ISOLATES` for I/O-bound
endpoints: four processes of two isolates on an eight-core machine.
Container platforms do the same with replicas; use one process per
replica there ([Several replicas](#several-replicas)).

### Several replicas

Replicas of one server behind a load balancer (Kubernetes, ECS, Cloud Run,
several VMs) often each run with `APP_PROCESSES=1`, so the check above does
not see them. Tell the server with `APP_CLUSTERED=true`: it then refuses to
start, in every replica and whatever `APP_PROCESSES` is, while one of these
keeps its state where the other replicas cannot see it:

| Setting | What each replica would keep for itself | Shared |
| --- | --- | --- |
| `CACHE_STORE` | cached values, and the revoked token ids of `auth.jwt` | `database`, `redis` |
| `CACHE_LIMITER` | rate limits (unset: the `process` store) | `database`, `redis` |
| `QUEUE_UNIQUE_LOCK_STORE` | unique-job and debounce locks, and the scheduler's `withoutOverlapping` and `onOneServer` locks | `database`, `redis` |

`memory` (`array`) and `process` are kept in one process, and `file` on one
machine: replicas seldom share its directory, so `APP_CLUSTERED=true`
refuses it too (the `APP_PROCESSES` check alone accepts it, since processes
of one machine share it). Replicas whose `file` store is on shared storage
need `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`, which also turns off the
check of the other two settings. A store added with `CacheManager.extend`
under another name is not checked. Maintenance mode is another piece of
state each replica would keep for itself: keep it in a shared store with
`APP_MAINTENANCE_DRIVER=cache` ([Several servers](#several-servers)).

```dotenv
APP_CLUSTERED=true
CACHE_STORE=database
CACHE_LIMITER=database
QUEUE_UNIQUE_LOCK_STORE=database
```

With `APP_CLUSTERED` unset, a production server (`APP_ENV=production`)
with such a store still starts, and logs one warning at boot naming the
stores: if the app runs as several replicas, set `APP_CLUSTERED=true` and
move them to `database` or Redis; if it is a single instance, set
`APP_CLUSTERED=false` to silence it. `APP_CLUSTERED=false` checks nothing
more (the `APP_PROCESSES` check still runs), and
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true` accepts per-instance state under
both; a value of it that is not a boolean is read as unset for the
warning, and refused where the server would refuse. The check runs where
`Application.serveWith` serves (`bin/server.dart`, `dartisan serve`,
`reverb:start`), once per server: with `APP_PROCESSES` above 1, in the
parent after its own check and before any process starts, not in the
children; otherwise before the embedded queue and scheduler start.
`queue:work`, `schedule:run` and the other commands do not run it, so give
them the environment of the replicas. `dartisan doctor` reports what
`APP_CLUSTERED=true` refuses as an error; it leaves out the warning, which
would fail `doctor --production`. Laravel has no such check (its default
`CACHE_STORE` is `database`): it is a Daravel addition.

## Load shedding

Without a limit, an overloaded worker accepts every connection `dart:io`
hands it and answers them later and later, until every client times out at
once. Two per-worker limits refuse a request at once instead, with
`503 Service Unavailable`, `Retry-After: 1` and a JSON body, before routing,
middleware or a request scope run. A body-less request keeps its keep-alive
connection; one whose body was not read has it closed. The health
probes (`/up`, `/up/ready`) are never refused, so a worker under load is not
restarted for being busy. Both are off (`0`) by default; projects
created by `dartisan new` set `HTTP_MAX_QUEUE_DELAY=200ms` in their
`.env.example`.

- `HTTP_MAX_IN_FLIGHT=N` (`serve --max-in-flight=N`) caps the requests one
  worker handles at the same time. A slot is held until the response is
  written and `terminate()` (deferred work) has run; an upgraded WebSocket
  holds a socket, not a slot. This bounds requests that *wait*: a worker
  whose handlers await PostgreSQL, Redis or another service. It cannot see
  synchronous work: a handler that only touches SQLite or the CPU finishes
  inside one event-loop turn, so a second request is never in flight next
  to it, however long the queue in front of the worker grows.
- `HTTP_MAX_QUEUE_DELAY=200ms` (`serve --max-queue-delay=200ms`) refuses
  requests while the worker's event loop runs more than that late. A timer
  ticks every 5 ms and measures its own delay, smoothed over a few ticks;
  that delay is how long a request has been waiting in the socket and
  event queues before the engine sees it, whatever the handler does. This
  is the limit that sees CPU-bound or SQLite work, which the in-flight
  limit cannot; measure its effect under your own load (`bench/` scenario
  12). Under a supervisor each worker measures its own loop.

Workers share the port with `shared: true`, so the kernel spreads
*connections*, not requests, over them: one worker can be full while
another has room, and the server refuses a request before all
`APP_ISOLATES × HTTP_MAX_IN_FLIGHT` slots are taken. A reverse proxy that
opens several upstream connections evens this out.

A worker holds at most one request per keep-alive connection, so its queue
is at most its connections times the time a request takes.
`HTTP_MAX_QUEUE_DELAY` can refuse only when that is longer than the limit:
when the worker serves fewer than about its connections ÷
`HTTP_MAX_QUEUE_DELAY` requests a second (512 connections and 50 ms: about
10 000). There it answers about that many a second, refusals included, and
a load above that waits in the clients or the proxy for a free connection,
where no limit of the worker sees it.

Pick the values from a load test (scenario 12 of `bench/` runs one at a
fixed arrival rate above capacity):
`HTTP_MAX_QUEUE_DELAY` is the queueing delay you are willing to add to a
response, and `HTTP_MAX_IN_FLIGHT` is about 2–4× `DB_POOL_SIZE` for a
worker doing database work. For an application on PostgreSQL the in-flight
limit is the one that bounds latency, since a worker waiting on the
database does not lag; `HTTP_MAX_QUEUE_DELAY` catches CPU-bound work. Refusals
are counted in `http_requests_shed_total{worker="..."}` on `/metrics` (one
series per worker, as `http_requests_in_flight`) and logged as a
warning at most once a second, naming the limit that was hit; a steady
stream of them means the server needs more isolates or instances, not a
higher limit.

## Graceful shutdown and rolling deploys

On `SIGTERM` (or `Application.restart`, `reverb:restart`) the server
drains in this order:

1. `/up` and `/up/ready` answer `503`, so the load balancer or the
   platform stops sending new traffic here.
2. It stops accepting new connections. The connections accepted just
   before, whose request is still on its way, are kept and answered, for
   up to `ServeOptions.drainGrace` (250 ms by default, bounded by
   `SHUTDOWN_TIMEOUT`).
3. Every response during the drain carries `Connection: close`, so a
   keep-alive client opens its next connection elsewhere instead of
   sending it on one about to close.
4. Requests in progress finish within `SHUTDOWN_TIMEOUT`; open WebSockets
   are told the server is going away (spread over `REVERB_DRAIN_SPREAD`
   for the Pusher server).

A connection that is still in the kernel's accept queue when step 2
begins is refused: point the load balancer's health check at `/up/ready`
and give it time to take the server out of rotation before the signal
(Kubernetes: a short `preStop` sleep; systemd and Caddy: Caddy's active
health check). The server speaks plain HTTP; TLS is ended in front of it.

## Relic HTTP engine (experimental)

Daravel serves HTTP with `dart:io`. From 1.30 the package
`daravel_relic_native` adds a second engine, experimental, on Serverpod's
[`relic_native`](https://pub.dev/packages/relic_native): a native library
accepts the connections, parses HTTP/1.1 and writes the responses in
native code instead of `dart:io`. Routing, middleware, the request scope,
body and header limits and the access log stay Daravel's. `dart:io` stays
the default, and the engine may change in a minor release while it is
experimental.

**Run it only behind a reverse proxy that frames request bodies again**
(nginx with `proxy_request_buffering on`, its default; Caddy; HAProxy),
never with clients connecting to it directly. relic_native's request
framing differs from `dart:io`'s in ways a proxy in front may not share:
the engine refuses what it can recognise (below), but a proxy that passes
a request's bytes through unchanged could still read a request otherwise
than relic_native does.

```yaml
# pubspec.yaml
dependencies:
  daravel_relic_native: ^1.30.0
```

```dart
Application createApp() => Application.configure(basePath: '.')
    .withRelicEngine() // from package:daravel_relic_native
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build      # dart build cli: bundles the library
DARAVEL_ENGINE=relic build/server/bundle/bin/server
```

`DARAVEL_ENGINE` takes `io` (or nothing) for `dart:io` and `relic` for this
engine. The server's first line says which one serves:
`Daravel server listening on http://0.0.0.0:8000 (relic engine,
experimental)`. Build with `dart build cli` (`dartisan build`) or run with
`dart run`; `dart compile exe` refuses packages with build hooks, and
relic_native has one. The server serves with `dart:io`, after one warning
that says why, when:

- `DARAVEL_ENGINE` names an engine the application did not register
  (`withRelicEngine()` missing);
- the platform has no library: relic_native ships Linux (glibc 2.28 or
  newer), macOS and Windows, each on x64 and arm64. Alpine (musl) and an
  older glibc are refused before the library is loaded; on another target
  (32-bit, another operating system) the library does not load, which is
  caught;
- the CPU lacks what the library is compiled for: on Linux, checked from
  `/proc/cpuinfo`, x86-64-v2 with AES, PCLMUL and AVX on x64, AES and SHA2
  on arm64; on macOS x64, `hw.optional.avx1_0` and `hw.optional.aes`
  (`sysctlbyname`), so an x64 build under Rosetta 2 without AVX falls back;
  on Windows, AVX on x64 and the ARMv8 crypto extension on arm64
  (`IsProcessorFeaturePresent`). The AVX check needs Windows 10 2004 or
  later; older Windows (Windows Server 2016 and 2019 among them) falls back
  to `dart:io`. Windows has no feature for AES or PCLMUL, so a CPU with AVX
  but without AES-NI (some Core i3 of the Sandy Bridge and Ivy Bridge
  generations) passes the check, and the library then stops the process
  with an illegal instruction: on such a CPU, set `DARAVEL_ENGINE=io`.

`APP_ISOLATES` isolates share one relic_native server on the port; the
engine asks for a slot for each of them, past relic_native's default of
64.

| Variable | Default | |
|---|---|---|
| `HTTP_RELIC_CHUNKED_BODIES` | `false` | Takes request bodies in chunked transfer coding. Off, such a request is answered `411 Length Required` and its connection closed. Turn it on only behind a proxy that frames request bodies again (above), never with direct client access. |
| `HTTP_RELIC_INLINE_BODY` | `1048576` | The largest request body read before the request reaches the route (never more than `HTTP_MAX_BODY`); `0` streams every body to the route. |
| `HTTP_RELIC_MAX_CONNECTIONS` | `0` | The most connections relic_native keeps open at once; `0` sets no cap. |

Not served on this engine yet:

- WebSockets: a WebSocket handshake is answered `501` at once, with one
  warning. Serve WebSocket routes (Reverb, `router.ws`) with
  `DARAVEL_ENGINE=io`.
- [Load shedding](#load-shedding) (#753, pending): `HTTP_MAX_IN_FLIGHT` and
  `HTTP_MAX_QUEUE_DELAY` are not applied; the server warns when either is
  set.
- `ServerEngine.acceptedConnections` stays 0.

### What differs from dart:io

The same application gives the same responses on both engines; these are
the differences on the wire, as the tests of `packages/daravel_relic_native`
and probes of both engines found them:

- **Request framing.** A request whose transfer coding does not end in
  `chunked`, names `chunked` twice, or comes with a `Content-Length`, and
  a `Content-Length` that is not plain digits, is 2^53 or more, or holds
  two different values, is refused with `400` and its connection closed,
  by relic_native or by the engine; `dart:io` takes some of them. A
  transfer coding spelt `Chunked` gets relic_native's `400` too. A chunked
  body is refused with `411` unless `HTTP_RELIC_CHUNKED_BODIES` is on.
- **Header limits.** relic_native refuses a request head (the request line
  and the header fields) over 16 KiB, or with more than 128 fields, itself:
  `431` with no body, the connection closed, no log line, not counted.
  Below that, `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADER_LINE_BYTES` and
  `HTTP_MAX_HEADERS` apply as on `dart:io`, with Daravel's JSON `431` and
  its log line; a limit set higher has no effect past relic_native's.
- **Requests relic cannot read** get a `400` of relic's, without
  Daravel's JSON body and without a log line, where `dart:io` routes them
  or answers with Daravel's `400`:
  - a method other than the nine standard ones (`GET`, `HEAD`, `POST`,
    `PUT`, `DELETE`, `PATCH`, `OPTIONS`, `TRACE`, `CONNECT`), and a method
    not in capitals (`get`, `PURGE`, `QUERY`): an empty `400`, and the
    connection closes;
  - a head that does not parse (a NUL byte in a field, two
    `Content-Type` fields): an empty `400`, and the connection closes;
  - two `Host` fields (`dart:io` takes the last): the same;
  - a `Host` with an empty port (`app.example:`), a target with a
    `#fragment`, `OPTIONS *`, a target in authority form (`CONNECT
    host:443`), a path or query whose `%` escapes are not UTF-8
    (`?q=%FF`), and a `Content-Type` that does not parse on a request with
    a body: `400 Bad Request` in plain text. This `400` keeps the
    connection open, and the next request on it is answered; after a body
    relic_native streams (over 1 MiB) the next request is lost instead,
    and the connection closes when `HTTP_REQUEST_TIMEOUT` passes.
- **`Expect`.** `Expect: 100-continue` is answered `100 Continue` by
  relic_native before the route runs, so also when the route then refuses
  the body (a `404`, a `413` for a length declared over `HTTP_MAX_BODY`):
  the client starts sending it, and gets the answer while it does.
  `dart:io` sends none, and the client sends its body after a short wait.
  Any other `Expect` gets relic_native's `417` and the connection closes,
  where `dart:io` routes the request.
- **Request bodies.** A body up to 1 MiB (`HTTP_RELIC_INLINE_BODY`, or
  `HTTP_MAX_BODY` when lower) is read whole before the request reaches the
  route; `dart:io` hands the request over at once. While it arrives no
  route runs, so a client that goes away mid-body leaves no log line, and
  a client that stops sending gets `408` once `HTTP_REQUEST_TIMEOUT`
  passes without a byte. That timeout bounds each wait, not the whole
  body: a client that sends a byte now and then holds its connection and
  up to 1 MiB of memory for as long as it goes on. The proxy in front
  bounds that (nginx `client_body_timeout`, and its buffering of the
  body). A larger body streams to the route, and `HTTP_MAX_BODY` refuses
  it with `413` as on `dart:io`. A body declared over `HTTP_MAX_BODY` is
  refused with `413` when the route reads it, before a byte of it is read,
  and the connection closes after the lingering close below.
- **A body left unread or refused.** When the route leaves a streamed body
  unread (a `401`, a `404`), or it is refused (`HTTP_MAX_BODY`, framing
  refused before routing), the engine reads the rest of the body and
  throws it away, for up to 2 seconds (`HTTP_REQUEST_TIMEOUT`, when
  shorter) and 64 MiB, and then closes the connection, so a client still
  sending reads the answer instead of a reset. An answer with a body goes
  at once, before that read; a client that sends nothing more keeps its
  connection for those 2 seconds after it. An answer without a body waits
  for the read, up to those 2 seconds, since relic_native closes the
  connection as soon as it has written one: a `204` or a `304`, the answer
  to a `HEAD` request, and an empty answer (a redirect, a `202` with no
  body). `dart:io` answers first and reads on for up to a second. A
  client still sending past those bounds may get a reset after the
  answer. relic_native 2.0.1 can read and drop such a body itself and
  keep the connection, but a request sent right after the response was
  then sometimes lost, so the engine closes instead.
- **A chunked body that does not decode** (with
  `HTTP_RELIC_CHUNKED_BODIES` on) fails the route's read as on `dart:io`:
  a `400` (`Malformed request body.`), and the connection closes. That
  `400` reaches the client, where `dart:io` closes the connection without
  an answer. relic_native reports a client that goes away in the middle
  of a chunked body the same way, so it is logged with that `400` too,
  where `dart:io` logs `499`.
- **Responses.** relic_native adds a `Date` field, writes the fields in an
  order of its own and uses its own reason phrases (`418` has none,
  `dart:io` writes `Status 418`). It answers an HTTP/1.0 request with
  `HTTP/1.1`; one that asks for `Connection: keep-alive` keeps its
  connection, any other is answered with `Connection: close`, where
  `dart:io` answers `HTTP/1.0` and closes. `Content-Type` goes out as the
  response has it, as on `dart:io`. A response field value with a control
  character (DEL included, which `dart:io` sends), or a body longer or
  shorter than its `Content-Length`, is a failed write: logged, counted,
  and the connection is dropped. A response body held in memory (text,
  JSON) is handed to relic_native whole, so a client that resets the
  connection before reading it is not a failed write; `dart:io` counts it
  as one.
- **Timeouts.** relic_native gives a client 10 seconds to send the request
  head (`408` past it). `ServeOptions.idleTimeout` closes idle keep-alive
  connections as on `dart:io`.
- **The drain.** On `SIGTERM` relic_native keeps accepting during
  `drainGrace` (every response carries `Connection: close`), then stops
  accepting and closes idle connections; a request that arrives on a
  connection still open after that gets relic_native's `503`. A
  connection accepted near the end of the grace whose request relic_native
  has not read yet is closed without an answer: its client sees the
  connection close before a response, which a client that retries an
  idempotent request takes as a reason to retry. `dart:io` stops accepting
  first. `/up/ready` answers `503` from the start of the drain on both, so
  point the load balancer at it as above.
- **Logs.** relic's own log lines are dropped: they name the path and
  query, which may carry a signed URL's signature. The application's
  `print` goes where it goes on `dart:io`.

### Licences

`daravel_relic_native` is MIT-licensed, like the rest of Daravel. It is
built on relic_native (BSD-3-Clause), part of Serverpod's Relic, and is an
independent Daravel package, not affiliated with, sponsored by or endorsed
by Serverpod AB or the Relic authors. `dart build cli` adds relic_native's
prebuilt library to the bundle, and that library statically includes
AWS-LC (Apache-2.0/ISC, with MIT and MIT-0 parts), zio and ztls (MIT), the
Zig runtime (MIT) and, on Windows, parts of mingw-w64; on Linux it also
holds a few objects of glibc's `libc_nonshared` (LGPL-2.1-or-later, with
glibc's exception for linking them into any program). An application
distributed to others (a Docker image, an installer, a customer's server)
ships the package's
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_relic_native/THIRD_PARTY_NOTICES.md)
with it. Apache-2.0 does not go with GPL-2.0-only: an application under
that licence should not distribute the library.

## Topology

Run Daravel behind a reverse proxy (Caddy, nginx) that terminates TLS and
compresses responses, and trust that proxy explicitly:

```dart
TrustProxiesMiddleware(proxies: ['10.0.0.0/8'])
```

Without it, `X-Forwarded-*` headers are ignored.

On the [relic engine](#relic-http-engine-experimental) the proxy is not
optional: it has to frame request bodies again (nginx's default request
buffering, Caddy, HAProxy), and no client reaches the engine directly.

Let that proxy buffer responses (nginx `proxy_buffering on`, its default):
it reads a large response at once, so a client that stops reading holds the
proxy's buffer, not one of the application's in-flight slots. Daravel
itself does not limit a client that stops reading such a response yet;
[server-sent events and WebSockets](responses.md#server-sent-events-and-websockets)
have limits of their own.

## Secrets: encrypted environment files

`dartisan env:encrypt` writes `.env.encrypted` (or `.env.production.encrypted`
with `--env=production`) in the format of `php artisan env:encrypt`, so either
framework can read the file the other wrote. The encrypted file can be
committed; the key stays in your secret manager:

```bash
dart run bin/dartisan.dart env:encrypt --env=production   # prints a new key
dart run bin/dartisan.dart env:encrypt --readable         # names stay visible in diffs
dart run bin/dartisan.dart env:decrypt --key=base64:...   # back to .env
```

At runtime, set `DARAVEL_ENV_ENCRYPTION_KEY` (or `LARAVEL_ENV_ENCRYPTION_KEY`)
and the application decrypts `.env.encrypted` and `.env.{APP_ENV}.encrypted`
in memory at boot; no plain `.env` is written to disk. The generated
`.dockerignore` lets encrypted files into the image. A wrong key stops the
boot with a clear error, and `dartisan doctor` warns when an encrypted file
has no key.

`dartisan env:obfuscate --only=API_TOKEN` writes a Dart class whose values are
XOR-masked, so they do not show up when `strings` reads the compiled
application (useful for keys compiled into a client). On a Linux host that is
`lib/libdartaotserver.so`, not the launcher `bin/server`: check with
`strings -a lib/libdartaotserver.so`, or search the whole bundle. This is
obfuscation, not encryption: the mask ships in the same compiled application,
so it does not replace `env:encrypt` for real secrets.

## One process: embedded queue and scheduler

Small deployments (one VPS, one container) can run HTTP, a queue worker and
the scheduler in one process:

```bash
dart run bin/dartisan.dart serve --embed-queue --embed-scheduler
SERVER_EMBED_QUEUE=true SERVER_EMBED_SCHEDULER=true bin/server   # same, from the bundle
```

The queue worker (on `SERVER_EMBED_QUEUES`, default the default queue) and
the scheduler each run in their own isolate, so jobs never block the HTTP
event loop. They share the server's coordinator, so the `process` cache
store, rate limits and locks are the same ones the HTTP workers see: a
token a job revokes is refused on the next request. An isolate that ends on
its own (a worker restarting after `queue:restart` or after a job timed out)
is started again at once; a crashed one after a second per crash in the last
minute, and once a minute, logged as an error each time, after more than
five crashes in a minute, so it is never given up while the server runs. An
uncaught asynchronous error in either isolate (a fire-and-forget future in a
listener or a background task) is logged instead of ending it. On `SIGTERM` the current job or tick finishes before the process
exits. Scheduled console commands run when
the server is started with `dartisan serve`; started as `bin/server`, the
embedded scheduler runs jobs, closures and `exec` tasks. Embedding needs a
file or PostgreSQL database (an in-memory SQLite database is refused) and a
queue other than `memory`, whose jobs stay in the isolate that dispatched
them (`serve` refuses it, as it does with `APP_ISOLATES` above 1). For
several instances, keep one embedded scheduler (or run `schedule:work`
separately) and scale queue workers on their own.

## Google Cloud Run

The generated `Dockerfile` runs on Cloud Run unchanged: it listens on the
injected `PORT`, logs JSON to stdout (Cloud Logging parses it) and ships
`bin/dartisan` next to `bin/server` for one-off commands.

```bash
REGION=asia-southeast2
IMAGE=$REGION-docker.pkg.dev/$PROJECT/daravel/api:$(git rev-parse --short HEAD)
SQL=$PROJECT:$REGION:main          # Cloud SQL for PostgreSQL instance

gcloud artifacts repositories create daravel --repository-format=docker --location=$REGION
gcloud builds submit --tag $IMAGE

# Secrets once: the APP_KEY from `dartisan key:generate --show` and the DB password
printf '%s' 'base64:...' | gcloud secrets create app-key --data-file=-
printf '%s' '...'        | gcloud secrets create db-password --data-file=-

gcloud run deploy api --image $IMAGE --region $REGION \
  --add-cloudsql-instances $SQL \
  --set-env-vars "DB_CONNECTION=pgsql,DB_HOST=/cloudsql/$SQL,DB_DATABASE=app,DB_USERNAME=app,APP_ISOLATES=2,DB_POOL_SIZE=5,SHUTDOWN_TIMEOUT=8s,QUEUE_CONNECTION=database" \
  --set-secrets "APP_KEY=app-key:latest,DB_PASSWORD=db-password:latest" \
  --cpu 2 --memory 512Mi --concurrency 200
```

- **Cloud SQL.** `--add-cloudsql-instances` mounts the instance's Unix socket
  under `/cloudsql/`; `DB_HOST` set to that directory connects through it
  (as in Laravel). Keep `DB_SSLMODE=disable` for the socket; with a private
  IP instead, set `DB_HOST` to the IP and `DB_SSLMODE=require`.
- **Connections.** Each isolate has its own pool, so the database sees up to
  `instances × APP_ISOLATES × DB_POOL_SIZE` connections. Cap
  `--max-instances` to fit the instance's `max_connections`.
- **Isolates.** Match `APP_ISOLATES` to `--cpu`.
- **Instances.** Cloud Run starts several instances of the service: add
  `APP_CLUSTERED=true` and put the cache, the rate limits and the locks in
  the database ([Several replicas](#several-replicas)).
- **Shutdown.** Cloud Run sends `SIGTERM` and kills the container 10 seconds
  later; `SHUTDOWN_TIMEOUT=8s` drains in-flight requests inside that window.
- **Probes.** Point the startup probe at `/up/ready` (it checks the
  database) and the liveness probe at `/up`, in the service YAML or the
  console.

Migrations run as a Cloud Run job from the same image, before traffic moves
to the new revision:

```bash
gcloud run jobs deploy migrate --image $IMAGE --region $REGION \
  --set-cloudsql-instances $SQL \
  --set-env-vars "DB_CONNECTION=pgsql,DB_HOST=/cloudsql/$SQL,DB_DATABASE=app,DB_USERNAME=app" \
  --set-secrets "APP_KEY=app-key:latest,DB_PASSWORD=db-password:latest" \
  --command /app/bin/dartisan --args migrate
gcloud run jobs execute migrate --region $REGION --wait
```

Cloud Run services only run while they handle requests, so background work
goes to jobs started by Cloud Scheduler, built the same way: the scheduler
as `--args schedule:run` every minute, and queue workers as
`--args queue:work,--stop-when-empty,--max-time=540` every few minutes. For
a steady queue, run `queue:work` on a VM instead (next section).

## VPS with systemd and Caddy

Build the bundle on a machine with the same OS and CPU architecture as the
server (or in CI), with `bin/dartisan` included:

```bash
dart run bin/dartisan.dart build --with-cli
RELEASE=/srv/api/releases/$(date +%Y%m%d%H%M%S)
rsync -a build/server/bundle/ deploy@vps:$RELEASE/
ssh deploy@vps "cd $RELEASE && ln -s /srv/api/shared/.env .env \
  && ln -s /srv/api/shared/storage storage \
  && ./bin/dartisan migrate && ./bin/dartisan doctor --production \
  && ln -sfn $RELEASE /srv/api/current \
  && sudo systemctl restart api api-queue api-schedule"
```

The application reads `.env` from its working directory, so each release
links the shared `.env` and `storage/`. Rolling back means pointing
`current` at the previous release and restarting.

`doctor` checks the directory it runs in, which is why the command above
changes to the release first: there it reports `Build bundle at ...` and
checks the release's `.env`, that `storage/` is writable, the database and
the port. Only the checks of the source tree (`package_config.json` with
`--fix-tooling`, the pubspec's sqlite3 hook) do not apply to a bundle, and
one line names them as skipped. Started by its path from another directory,
`doctor` still finds the bundle beside its executable, but warns: the
application reads `.env`, `storage/` and `public/` from the working
directory, so `bin/server` and `bin/dartisan` must be started in the bundle
directory (the units below set `WorkingDirectory`). With `--production` that
warning fails the gate.

`/etc/systemd/system/api.service`:

```ini
[Unit]
Description=Daravel API
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/server
Environment=APP_ISOLATES=4 SHUTDOWN_TIMEOUT=25s
LimitNOFILE=65536:524288
Restart=always
RestartSec=2
KillSignal=SIGTERM
TimeoutStopSec=30
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/srv/api/shared/storage
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

`LimitNOFILE` raises the number of files the server may hold open (the
soft limit, keeping systemd's hard limit). Every connection is one, and so
is every database connection and open file; systemd's default for a
service is 1024 (`DefaultLimitNOFILE=1024:524288`), and the Dart VM does
not raise it. Past it the server stops accepting: new connections wait in
the kernel's queue without an answer until a file is closed, so clients
and the proxy time out, and nothing is logged for them; anything else that
opens a file or a connection fails with `Too many open files`. The queue
and scheduler units below hold few files and keep the default; an embedded
queue or scheduler runs in the server's process and shares its limit.

The workers are the same unit with another command; both stop cleanly on
`SIGTERM` after the current job:

```ini
# /etc/systemd/system/api-queue.service ([Unit]/[Install] as above)
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan queue:work --max-time=3600
Restart=always
TimeoutStopSec=90

# /etc/systemd/system/api-schedule.service
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan schedule:work
Restart=always
```

`--max-time` restarts the queue worker every hour, and `dartisan
queue:restart` asks running workers to exit after their current job (for
example at the end of a deploy). Set `TimeoutStopSec` above the longest job.

Caddy terminates TLS (certificates are automatic) and compresses responses.
`/etc/caddy/Caddyfile`:

```caddyfile
api.example.com {
	encode zstd gzip
	reverse_proxy 127.0.0.1:8000 {
		health_uri /up
	}
}
```

Keep `APP_HOST=127.0.0.1` (the default) so the server is only reachable
through Caddy, and trust it with `TrustProxiesMiddleware(proxies:
['127.0.0.1/32'])`. To move a Laravel application over endpoint by endpoint
behind the same Caddy, see [Migrating from Laravel](migrating-from-laravel.md).

## Backups

`dartisan db:backup` copies a SQLite database while the server keeps
running. It uses SQLite's `VACUUM INTO`, which writes a consistent,
compacted copy even while other connections write (copying the file with
`cp` can catch a write half done), checks the copy with
`PRAGMA integrity_check`, and never overwrites a file:

```bash
dart run bin/dartisan.dart db:backup                  # storage/backups/database-<time>.sqlite
dart run bin/dartisan.dart db:backup --keep=14        # and delete all but the newest 14
dart run bin/dartisan.dart db:backup --output=/mnt/backups/app.sqlite
```

Schedule it in `routes/console.dart`, and copy `storage/backups` off the
server (object storage, another machine):

```dart
schedule.command('db:backup', ['--keep=14']).dailyAt('02:00');
```

On PostgreSQL and MySQL the command explains the native tool instead
(`pg_dump --format=custom`, `mysqldump --single-transaction`), which
backs those servers up consistently without stopping them.

## Maintenance mode

```bash
dart run bin/dartisan.dart down --retry=60 --with-secret   # prints the bypass path
dart run bin/dartisan.dart up
```

`down` writes `storage/framework/down` in Laravel's format, and running
servers answer `503 {"message": "Service Unavailable"}` (with `Retry-After`
and `Refresh` when given) within a second, without a restart. The health
routes (`/up`, `/up/ready`) and `--except=/path` stay available; an
`except` entry matches as in Laravel's maintenance stub, without the
slashes around it and with `*` for any text (`--except='api/docs/*'`).
Visiting `/<secret>` sets a `daravel_maintenance` cookie (HMAC-signed,
valid for 12 hours, as Laravel's) that lets you use the application while
it is down. A `retry` or `refresh` that Laravel stored as text (`"15"`, or
an HTTP date for `retry`) is sent too; any other text is not. Laravel's
`redirect` and `template` are not applied.

`down` and `up` boot the application, in the project's root even when run
from a directory under it, to find where maintenance mode is kept; if a
broken deploy stops the boot, delete `storage/framework/down` by hand
(file driver).

### Several servers

The file is on one machine's disk. With several servers (containers,
autoscaled instances), keep maintenance mode in a cache store they share,
as Laravel's `APP_MAINTENANCE_DRIVER=cache` does:

```dotenv
APP_MAINTENANCE_DRIVER=cache
APP_MAINTENANCE_STORE=redis   # unset or empty: CACHE_STORE
```

An unset `APP_MAINTENANCE_STORE` is the default store, `CACHE_STORE`,
where Laravel's skeleton `config/app.php` falls back to `database`.

`down` on any machine then stores the same payload under Laravel's key,
`illuminate:foundation:down`, after the store's `CACHE_PREFIX`, with no
expiry, and every server answers 503 within a second; `up` deletes the
key. Each server isolate reads the store at most once a second; after
its first read it reads in the background, so requests do not wait. The
store must be one the servers share (`redis`, `database`, a `file` store
on shared storage): `down` and `up` refuse the `memory` and `process`
stores, which live in the command's own process, and a boot outside
`APP_ENV=testing` logs a warning for them. An unknown store name fails the
boot.

If the store cannot be read, a server keeps the state it read last: a
site that is down stays down and a site that is up stays up. It logs one
error until a read succeeds again (then a notice). A server that has
never read the store, one that starts during an outage, answers as down
(503) until it can: only its health routes stay open, since the
payload's `except` and secret are not known yet. Laravel's middleware
reads the store on every request and lets the error fail that request
instead. `down` and `up` print `Failed to enter maintenance mode: ...`
(or `disable`) and exit 1 when the store fails, as Laravel's commands do.

A Laravel application sees the same state when both use one Redis with
the same `REDIS_PREFIX` and `CACHE_PREFIX` (Laravel's `cache.prefix`,
`laravel-cache-` for an `APP_NAME` of Laravel), and `REDIS_SERIALIZER=php`
so both read the payload
([Redis](redis.md#with-laravel-on-the-same-redis)). Do not share a
`database` cache table and prefix with Laravel for this: Daravel reads
Laravel's `serialize()` text there as a miss, and Laravel's `unserialize`
fails on the JSON Daravel writes, so after a Daravel `down` every Laravel
request fails. Keep a different `CACHE_PREFIX` for each on a shared table.

## Production checklist

- `APP_ENV=production`, `APP_DEBUG=false` (boot fails otherwise unless
  explicitly allowed), a 32-byte `APP_KEY` from a secret manager (the
  server does not start in production without one; `migrate` and the other
  commands that do not serve still run).
- With an `https` `APP_URL`, `SESSION_SECURE_COOKIE=true`: otherwise a
  production boot logs a warning and `doctor --production` fails.
- `dart run bin/dartisan.dart doctor --production` checks configuration,
  database reachability, public `/metrics`, `QUEUE_CONNECTION=sync` and
  more; run it in the container entrypoint.
- Health endpoints: `/up` (liveness) and `/up/ready` (readiness). Each
  worker runs the readiness checks once at a time and answers the probes of
  the next second from that result, so frequent probes cost one run per
  second, not one per probe. Without `APP_DEBUG` the `/up/ready` body leaves
  out what a failing check said (a host, a connection string): it goes to
  the log.
- Run `queue:work` and `schedule:work` as separate processes.
- Several replicas: `APP_CLUSTERED=true`, with `CACHE_STORE`,
  `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE` on `database` or Redis
  ([Several replicas](#several-replicas)); one instance:
  `APP_CLUSTERED=false`.
- Open files: a limit well above the connections the server takes at once
  (`LimitNOFILE` under systemd, `--ulimit nofile` or `ulimits` in Docker);
  the default of both can be 1024.
- Logs: `LOG_STACK=json` for structured logs; secrets are redacted: values
  under `LOG_REDACT` keys (whatever their case and `-`/`_`, as `X-Api-Key`)
  in every map, list and set of the context, and in `Headers`; a value
  that cannot be read is marked, and logging never throws or hangs on one.
  Control characters (also DEL, C1 and the Unicode line separators) are
  written as escapes, in the console and in JSON lines, so one log entry
  stays one line.
