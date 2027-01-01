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
2. **Fast Cold Starts (*about 11 ms to the first response*):**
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

`dartisan doctor --production` requires `APP_ENV=production` and checks database connectivity, the application key (`APP_KEY`), password hashing (`HASH_VERIFY`, `BCRYPT_ROUNDS`), that `/metrics` is protected and that the queue connection is not `sync`; see [Configuration](configuration.md). With `withSession()` and an `https` `APP_URL`, a session cookie that is not Secure (`SESSION_SECURE_COOKIE=false`, which `dartisan install session` wrote before 1.31) is a warning, so `doctor --production` fails until the line is removed or says `true`. Jobs left waiting on the database queue are a note, not a failure, so a backlog never blocks the deploy that would drain it.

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

`bin/server` takes no arguments but one; its settings come from the environment
and `.env` (`APP_PORT`, `APP_ISOLATES`, …). Since 1.35.0 the `bin/server.dart`
of a new project hands what it is given to
`serveWith(createApp, arguments: args)`, which then says so and ends with exit
code 64. Without `arguments:` a `--port=8080` is ignored. The one is
`serve:swap`, which serves nothing and asks the running server for a
[swap](#waiting-for-the-outcome).

With `arguments: args`, a server that cannot start (its port is taken, a setting
is wrong, a provider does not reach its database) writes `Error: …` to stderr and
ends with exit code 1, since 1.38.0. That is one line, or a list when the
configuration check refuses settings; `DARAVEL_DEBUG=true` adds the stack trace.

The bundle holds the executables and their libraries, not the files the
server reads from disk. `--include` copies those in at the same relative
path:

```bash
dart run bin/dartisan.dart build --with-cli \
  --include public --include database/migrations --include redis/lua
```

Paths are checked before the compile, and again against the built bundle
before the copy. These are refused, and a missing path fails the build:

- absolute paths, drive paths such as `C:public`, and paths outside the
  project, also through a symbolic link;
- `bin/` and `lib/`, the bundle's own, under any name the file system
  opens as them (`LIB` on Windows and macOS), and a link to them;
- `.env` files, also through a symbolic link;
- a path that holds the build output or lies in it, such as `build`.

Inside an included directory `.env` files are skipped (put `.env` on the
server) and symbolic links are not copied: the build lists them. Include
a link's target itself, or create the link on the server, as
`storage:link` does for `public/storage`. Named pipes, sockets and
devices are not copied either. Each path is checked again right before its
copy, copied aside in the bundle first and moved into place only when the
copy succeeded: a copy that fails (a full disk, or a file found turned
into a symbolic link or gone when its turn comes) leaves no partial copy
and fails the build. Empty directories are kept. `dart build` empties the
output directory first, so a deleted asset does not linger. A project
with a `public/` directory that is not included gets a reminder.

The build output directory and the directories above it (`build/` in the
project root included) are trusted: write access to them already allows
replacing the executable, so the checks on the bundle side (a bundle or a
target directory that became a symbolic link) are best effort. The rest
of the project tree is checked before the compile, again before each
include's copy, and entry by entry; a file swapped for a link between
its check and its copy is not caught, as `dart:io` copies by path. Only
symbolic links are guarded against: a hard link is the file itself and
is copied.

An application on PostgreSQL or MySQL does not need the SQLite library in
its bundle:

```bash
dart run bin/dartisan.dart build --no-sqlite   # no SQLite library in bundle/lib/ (about 1.7 MB smaller)
```

`--no-sqlite` sets `package:sqlite3`'s `source: system` build option only for
the build (in the workspace root's pubspec for a workspace member) and puts
the file back afterwards, also after Ctrl+C or a `SIGTERM`, so `dart run` and
`dart test` keep the bundled SQLite that tests usually rely on. After a
`SIGKILL` the next build takes the section out. It refuses when `DB_CONNECTION` is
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
download from GitHub failed: `package:sqlite3` before 3.9.1 does not check
the HTTP status, so an error response shows up as a wrong hash. `dartisan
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
cache store, locks, metrics) goes through the coordinator, one per
process, whatever the number of isolates
([how much it carries](operations.md#how-much-the-coordinator-carries)). Start with one
isolate per vCPU, within
[what the VM runs at the same time](#isolates-that-run-at-the-same-time),
and measure (see [Performance](performance.md)).
SQLite `:memory:` cannot be shared between isolates. SQLite is for
development, tests and single-isolate deployments; use PostgreSQL for
production with `APP_ISOLATES` greater than 1
([why](database.md#sqlite-or-postgresql)). Sizing isolates, connections and
limits is in [Operations](operations.md).

The server starts serving once every worker is ready. A worker that
reports an error, exits, or is not ready within `SERVER_READY_TIMEOUT`
(30 seconds) fails the start, and the workers already ready are stopped.
The workers boot at the same time, so what a provider does at boot takes
longer than in one isolate: raise the timeout when it needs more, or move
the work out of the boot. A worker that exits
unexpectedly later is started again after 1 second, then after 2, 4 and
8 seconds as such exits add up within one minute. The fifth unexpected
exit within a minute is a crash loop: the server shuts down, and
`Application.serveWith` returns exit code 1, which the generated
`bin/server.dart` sets as the exit code of the process.

On Windows, `dart:io` goes on handing new connections to a worker isolate that
crashed, or that had to be killed because it was blocked or not ready in time.
Such a connection waits until the next one comes, and the next one may then
wait in its place: a short delay under steady traffic, a timeout at the client
when there is little. So the supervisor collects the garbage of the process at
once when a worker ends that way, which releases what it held of the port. The
isolates wait meanwhile, longer the larger the heap; a warning in the log says
how long it took. A connection handed to a blocked worker before it is killed
can still wait that way. When the garbage cannot be collected, an error in the
log says so: restart the server then. Several processes of one isolate each
(`APP_PROCESSES` with `APP_ISOLATES=1`, [below](#several-processes)) do not
have this, since each has a port of its own.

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
| Embedded | one for `--embed-queue` (or as many as `SERVER_EMBED_QUEUE_WORKERS` names), one for `--embed-scheduler`, one for each `--embed-worker` |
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
are counted: at most each one's share of the processors, but 2 for
each of several HTTP isolates when the share is less (never more than the
processors), and at least 1. The hashing isolates of one HTTP isolate do
not take another's logins, and connections do not spread evenly between
the HTTP isolates, so with 1 each logins waited in one while another's
hashing isolate was idle (measured on 2 processors: 87% of the logins of
one HTTP isolate, 100% with 2 each). With the default
flags and four `Concurrency` workers that is 11 for one HTTP isolate (on
eleven processors or more), 2 for each of two (on two or more), and 1 for
each of three or more; with `DART_VM_OPTIONS=--new_gen_semi_max_size=64`
(32 at a time), 27 for one, 10 for each of two and 5 for each of three, on
27, 20 and 15 processors or more. Before 1.28.0 the default was one per processor: from 16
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
`DART_VM_OPTIONS=--new_gen_semi_max_size=64` the default then (27; 10 each)
gave, in one run, 4.0 and 3.7 ms and 78 and 76 logins a second: more
hashes at once, with the HTTP isolates still answering, take a larger
number or processes. With two HTTP isolates or more, the default leaves
room for the `Concurrency` workers of each, for an application that calls
`Concurrency.run` during a burst of logins; there, a larger
`--new_gen_semi_max_size` in `DART_VM_OPTIONS` (64 gave it back for two
HTTP isolates on 16 cores; more HTTP isolates or cores need more) is the
way to get the login throughput back without the stalls, rather than a
higher `HASH_CONCURRENCY`. (The first of those defaults is 16 now: at most
one per processor the server may use, and it was pinned to 16.)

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
(Caddy: `reverse_proxy` with the same addresses). A process that exits
unexpectedly is started again as a worker isolate is, after 1, 2, 4 and
8 seconds, and the fifth such exit within a minute, counted over all
processes, stops the server with exit code 1. While another process still
serves, the server stays up instead: it logs the crash loop as an error and
starts the one that exits again after 32 seconds. One that is started again
and does not listen within `SERVER_READY_TIMEOUT` (its boot hangs) is stopped
as by `SIGTERM`, and killed when it still runs after `SHUTDOWN_TIMEOUT` (on
Windows it is killed at once). That is one more such exit, and the wait before
the next try grows with such starts in a row, up to 32 seconds. The others serve on, and a
[swap](#swapping-to-a-new-release) takes over at any time. When none serves,
five starts in a row that did not come to listen stop the server with exit
code 1 too, however long they took: with two processes and the default
timeouts after about three minutes. The process manager then starts it anew.
While another program listens on the port of a process that exited, that
process is not started: an error in the log names the port, and each try
counts as one more exit and as such a start. The start of the server looks at
the ports too, before it starts the first process: a warning names one that
another program has, and the start fails when that is still so after 10 seconds,
or after `SERVER_READY_TIMEOUT` when that is shorter. A server of this
application with the same `APP_PORT` that runs already and does not stop, as
after a second start by mistake, fails the start after two seconds. The error
names its pid and its ports, whatever these are since a swap or with another
`APP_PROCESSES`, and also while a process of it is started again. One that stops
is waited for, on the ports it has, for the same time as another program.
Once it listens no more, the new one starts; `serve:swap` finds that one when
the last requests of the other have ended. A server with another `APP_PORT` runs
beside it from the same `storage/`; one that has a port of this one is waited for
like another program, and named. One whose
`storage/framework/server-<APP_PORT>.json` was deleted while it runs is found
only by a port that both want: it cannot be told from one that is stopping, or
that runs in another container. Two containers that share `storage/` and were
given the same host name count as one machine, unless the server is the same pid
in both, such as 1: give each a host name or an `APP_PORT` of its own. The ports
are not looked at again: a program that
takes a port between this look and the moment the process listens is taken for
the process, until that one exits because its port is taken.
A database that is down is no reason to stop: the processes listen without
it, and `/up/ready` answers 503 until it is back. Only an application that
waits for its database in its own boot (a service provider that runs a query)
does not get that far. Each process keeps its
own `process` cache store, rate limits and locks, so the server refuses to
start until `CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE`
point at `database` or Redis (`APP_PROCESSES_ALLOW_UNSHARED_STATE=true`
accepts per-process state). A store counts by the `scope` of its
values and its locks, whatever its name, also one of your own
(`withCacheStore`, `CacheManager.extend`): the processes share one of
`StateScope.cluster`, and one on the disk that implements
`MachineCacheStore`, as the `file` store does.
`CACHE_LIMITER=process`, also when unset, is always the built-in store. Combine with `APP_ISOLATES` for I/O-bound
endpoints: four processes of two isolates on an eight-core machine.
Container platforms do the same with replicas; use one process per
replica there ([Several replicas](#several-replicas)).

### What a lost isolate costs

An isolate that ends without closing (an `OutOfMemoryError`, a stack overflow, a
worker killed because its loop hung) takes the requests it was working on with
it: no code is left that could answer them. What else is lost depends on the
engine. Measured with two isolates and 2,000 requests a second for 30 seconds,
one isolate killed on the way:

| | `dart:io` | native, with `relic` |
|---|---|---|
| the server | replaces the isolate and serves on | ends with exit code 1 after 1.1 s |
| requests without an answer | 23 of 60,000, on connections of that isolate | 1,690 on connections that were cut, and 4,277 refused until the process ran again 2 s later |

The [native engine](#native-http-engine-experimental) with
[Daravel's own core](#daravels-own-core) replaces the isolate as `dart:io` does.
With `relic`, which serves where a build has no library of the core, run at
least two processes behind the proxy: with `APP_PROCESSES=2` the other one keeps
the server up while the first starts again, and only the requests in the lost
process are cut. On both engines, a proxy that tries a `GET` again on the other process hides
most of what is left; a write needs [`.idempotent()`](routing.md#safe-retries)
for that.

### What an outage costs

An isolate is not all that can end. This is how long clients noticed it when
one part of a whole system was killed, stopped or frozen: two processes of two
isolates, a queue worker, two schedulers, PostgreSQL and a Redis that keeps its
data, on one laptop under about 180 requests a second, each part several times.
For a part of the application the time runs from the act to the last request
that failed or took longer than half a second:

| | Median | Worst | What clients saw |
|---|---|---|---|
| one server process killed | 0.1 s | 0.1 s | its requests are cut, about 6; the other process serves on |
| a swap to a new release | 0 | 0 | nothing |
| the server restarted with `SIGTERM` | 3.5 s | 4.0 s | new connections are refused until it listens again |
| all of the server killed | 2.3 s | 2.3 s | the same, and its requests are cut, about 10 |
| the supervisor of `APP_PROCESSES` killed | 2.7 s | 6.6 s | the same as a restart: its processes finish what they have and end |
| the queue worker or a scheduler killed or restarted | 0 | 0 | nothing; the next job runs after about 2.5 s. A worker that was killed leaves the job in hand for after [`retry_after`](background.md#attempts-timeouts-and-retry_after), one that is asked to end finishes it first |
| the disk of the log full | 0 | 0 | nothing; the lines are lost, and the log says so once |

Most of these seconds are `RestartSec=2` of the
[units](#vps-with-systemd-and-caddy). The laptop itself stood still for a
moment now and then, which is in the worst times. For a store the time runs
from the moment it was back:

| | Median | Worst | What clients saw while it was away |
|---|---|---|---|
| PostgreSQL killed or restarted | 0.3 s | 1.6 s | `503` with `Retry-After` |
| PostgreSQL's connections ended | 0 | 0.5 s | at most 2 requests with `503`; the pool opens new ones |
| PostgreSQL frozen for 1 to 8 s | 0 | 3.2 s | requests wait, and are answered; once they hold every connection of the pool, new ones get `503` with `Retry-After` ([why](#a-pool-that-hands-out-nothing)) |
| Redis killed | 0 | 0.7 s | `503` for writes with a key and for what pushes a job; reads go on |
| Redis frozen for 1 to 8 s | 0 | 0.9 s | the same, after the timeout of the command |

No write that was answered with a success was lost in these runs, and no job.
A write with a key ran twice where
[`.idempotent()`](routing.md#safe-retries) says that it can, when its process
was killed between the commit and the stored answer; where the table had a unique
index on the key, that turned the second one down. A Redis that keeps no file
forgets jobs and keys ([Configuration](redis.md#configuration)).

### Swapping to a new release

With `APP_PROCESSES` above 1, or with
[`SERVER_SWAP=true`](#one-process-that-can-swap), `SIGHUP` to the supervisor
swaps its processes for new ones without a refused request:

1. It starts a new generation from what is now at the path it was started
   from (point a `current` symlink at the new release first), on the
   other bank of ports: `APP_PORT + N` to `APP_PORT + 2N - 1`, then back
   to the first bank at the next swap. The printed `upstream` block lists
   both banks.
2. It waits until each new process answers `/up/ready` with `200`
   (the health path of `withRouting`, with `/ready`; a port that accepts
   connections when there is none), within `SERVER_READY_TIMEOUT` (30 s).
   That covers the whole start of a process, its isolates included.
3. Then it stops the old generation as `SIGTERM` does: `/up/ready` answers
   `503`, it stops accepting, and requests in progress finish within
   `SHUTDOWN_TIMEOUT`. From here, a process that exits is restarted from
   the new release, and the crash count starts again.

When a new process exits, or is not ready in time, the old generation
serves on, and the new one is stopped as `SIGTERM` does: a process of it
that was ready may have requests in progress, which finish. Then
`Swap rolled back: <reason>` is logged, with what the readiness last
answered. A port of the other bank already in
use (another application on `APP_PORT + N`) refuses the swap before
anything starts, and so does a process there that an earlier swap or restart
asked for and that the system has not started yet. A new process counts as ready only when it answers
with its generation's token, so another server on its port is never
taken for it. A `SIGHUP` during a swap, or before every process of a
server that starts listens, is refused with a warning, not
queued. Run in a terminal, `SIGHUP` is the terminal's hangup (an ssh
session closed) and stops the server as `SIGTERM` does; the swap is for a
server run without one (systemd, a container, `nohup`). A container given
a terminal (`docker run -t`, Compose `tty: true`) has one too: there
`SIGHUP` stops it instead of swapping.

`/up/ready` must answer the supervisor without authentication from
`127.0.0.1` (`APP_HOST`): behind an authentication middleware, a `401`,
`403`, `404` or a redirect rolls every swap back after the timeout. The
supervisor sends its token in `x-daravel-process-token`, and the route
`withRouting` adds answers with it; a custom `/up/ready` route must echo
it too. Without it a swap is rolled back, and a process that was started
again after it exited does not count, in the crash loop of another one, as
one that still serves; one that has run since the start or the last swap
counts with any answer. With an `APP_HOST` that is not a loopback address
the token crosses the network in clear: it only tells a child from another
server, and grants nothing.

During the drain both generations run: what `SERVER_EMBED_SCHEDULER` and
`SERVER_EMBED_QUEUE` start (the scheduler, queue workers) runs in the old
and the new processes for up to `SHUTDOWN_TIMEOUT`. Give scheduled tasks
that must run once `onOneServer()` or `withoutOverlapping()`, on a shared
cache store.

The proxy must send requests only to processes that are ready: Caddy's
`health_uri /up/ready` (with `lb_try_duration`), HAProxy's
`option httpchk GET /up/ready`. nginx without active health checks sends
requests to a new process as soon as it listens, before it is ready, so
there its readiness only decides whether the swap goes on. The printed
block gives each server `max_fails=0`: otherwise a refused connection to
the idle bank marks it down for `fail_timeout` (10 s), and nginx would not
send a new generation requests for that long.

```
reverse_proxy 127.0.0.1:8000 127.0.0.1:8001 127.0.0.1:8002 127.0.0.1:8003 {
    health_uri /up/ready
    health_interval 1s
    lb_try_duration 5s
}
```

Set `SHUTDOWN_DRAIN_DELAY` to the proxy's check interval (`1s` here): an
old process then keeps its port open that long, `/up/ready` answering
`503`, before it closes it. Without it, a request the proxy sends in the
moment the port closes is reset: nginx and Caddy retry a `GET`, not a
`POST`. The delay comes out of the time the requests in flight have
within `SHUTDOWN_TIMEOUT`, so it takes at most half of it (a longer one is
cut, with a warning at the start).

The swap starts the same executable with the same arguments, so it suits
an AOT binary behind a symlink (`/srv/app/current/bin/server`): build the new
release next to the old one, move the symlink, send `SIGHUP` with
[`bin/server serve:swap`](#waiting-for-the-outcome), which tells how it
ended. Not on Windows.

Start the server through that symlink: by its whole path, or in a shell after
`cd /srv/app/current` as `./bin/server` (since 1.36.0). One that was started by
the path of its release, or found on the `PATH`, starts that release again at
every swap.

Start the server in the directory of its release
(`WorkingDirectory=/srv/app/current`). Every process then runs in the
directory of the release its program belongs to, also one that is started
again later: it reads `.env`, `public/`, `storage/` and the relative path of
a SQLite database there. The release before may be deleted once the swap is
done. Files that must outlive a release belong in a shared directory that
each release links to: `.env`, `storage/`, and a SQLite database, which
needs an absolute path when it is not in `storage/`. `public/` belongs to
the release. A server started in a directory that does not hold its bundle,
or that holds all the releases, keeps that directory for every process, and
an absolute `basePath` of `Application.configure` is used as it is. When the
directory a process should run in is gone, an error in the log says so and
the process runs in the directory of its bundle.

What places and sizes the server is read once, when it is started:
`APP_PROCESSES`, `SERVER_SWAP`, `APP_HOST`, `APP_PORT`, `APP_ISOLATES`,
`DB_POOL_SIZE`, `SERVER_EMBED_*`, `SERVER_MEMORY_*`, `SERVER_READY_TIMEOUT` and
`SHUTDOWN_TIMEOUT`, after which the supervisor kills a process that still drains.
Changing one of these takes a restart, not a swap. A release whose `.env` names stores that
the processes do not share, or that `APP_CLUSTERED=true` refuses, is rolled
back, as such a server refuses to start.

#### One process that can swap

`SERVER_SWAP=true` (since 1.36.0) gives a server of one process the supervisor
too: it starts the server as a process of its own on `APP_PORT`, and the next
release on `APP_PORT + 1`, then back. Without the setting nothing changes. All
that is said above holds, with these differences to several processes:

- `CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE` may stay
  `process`: one process serves at a time. A swap starts with empty ones, as a
  restart does, and during the drain the old process and the new one each count
  and lock for themselves. Use `database` or Redis for a lock that must hold
  then too.
- A process that exits is started again after a second, as by systemd, and
  nothing serves meanwhile.
- Embedded workers (`SERVER_EMBED_*`) go over to the new release: they start
  there once it has taken over, and never in one that is rolled back. The old
  release ends the tasks and jobs under way meanwhile, so the two overlap for
  that long, and a task of the current minute can run in both. With
  `QUEUE_UNIQUE_LOCK_STORE` on `database` or Redis, which both releases share,
  `onOneServer()` keeps it to one run and `withoutOverlapping()` keeps two runs
  apart. With the `process` store, which each release has for itself,
  `withoutOverlapping()` does not, and a task with `onOneServer()` never runs.
- The supervisor is one process more. It holds no database connection and
  answers no request; for the compiled starter application it took 25 MB of
  memory (20 MB of its own) beside the 33 MB of the server with four isolates,
  measured on Windows. During a swap the old server and the new one run side by
  side: leave room in the memory limit and in the database's connections for
  both.

A command that says itself how many processes it runs (`serve --processes=1`,
`reverb:start`) ignores the setting, and so does `serve --watch`.

#### Waiting for the outcome

`bin/server serve:swap` (since 1.36.0) sends the `SIGHUP`, waits until the swap
is over, the drain of the old processes included, and prints one line. A
deploy script needs only its exit code:

| Code | |
|---|---|
| 0 | the new release serves |
| 1 | the release before serves on: the swap was rolled back or refused, or started that one again because the server was not started through the symlink. Or another new release serves, to which the symlink leads by now, and not the one that asks. The line says why |
| 2 | no server that can swap runs here, it is stopping or ended meanwhile, a process of the new release has exited since it took over or could not be told that it did and is being replaced, a process that is to serve no more (of the release before, or of one that was rolled back) still runs though it was killed, another swap came after this one and the command does not know its own release (it runs from source), or the time was up |
| 64 | an option it does not know, or several servers run here and `--port` names none |

It waits as long as the running server gives a swap (`SERVER_READY_TIMEOUT`
and `SHUTDOWN_TIMEOUT`, and 12 seconds more), or `--timeout=<seconds>`.
`--port=<number>` names the `APP_PORT` of one of several servers. In a
checkout, `dartisan serve:swap` does the same.

Run it as the user of the server, on its machine (in its container), from the
new release. The running server writes what it does to
`storage/framework/server-<port>.json`, so `storage/` has to be one directory
that every release links to, on a file system with locks. The server holds the
lock of `server-<port>.lock` while it runs: a file that a killed server left
behind is not taken for a running one, and no other process that has its pid by
now gets the signal. Nor does pid 1, a server that is the first process of its
container: start it with an init (`docker run --init`). A server without a
`storage/` directory it can write to runs and swaps all the same; `serve:swap`
then answers 2, and a warning in the log of the server says why. A server that
was started by a version before 1.36.0 writes no such file: the first deploy of
1.36.0 takes a restart.

`bin/server.dart` has to hand its arguments on, as a new project does:
`Application.serveWith(createApp, arguments: args)`. One from before 1.35
without `arguments: args` starts a second server instead; since 1.36.0 it is
refused with code 64 on Linux.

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
check of the other two settings. A store of your own is refused
unless its scope is `StateScope.cluster`, whatever its name. Maintenance mode is another piece of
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
`reverb:start`): with `APP_PROCESSES` above 1, in the parent after its own
check and before any process starts, and again in each process, without the
warning, since a swap can start one with another `.env`; otherwise before
the embedded queue and scheduler start.
`queue:work`, `schedule:run` and the other commands do not run it, so give
them the environment of the replicas. `dartisan doctor` reports what
`APP_CLUSTERED=true` or `APP_PROCESSES` refuses as an error; it leaves out the warning, which
would fail `doctor --production`. Laravel has no such check (its default
`CACHE_STORE` is `database`): it is a Daravel addition.

Files are state too: a file one replica writes on a local disk is not on
the others, so a link another replica serves answers 404, and the file
goes with the replica. Where the server checks the stores, it also warns,
without refusing, about each disk that must be shared and keeps its files
on one machine (a local disk): with `APP_CLUSTERED=true` in every
environment, and with it unset in production, as for the stores.
`dartisan doctor` notes the same. A disk must be shared when something
says so with `withSharedDisk`: the media library does for `MEDIA_DISK`
([Media library](medialibrary.md)), and an application that keeps uploads
on its default disk declares it:

```dart
Application.configure(basePath: '.')
    .withSharedDisk(
      'FILESYSTEM_DISK',
      (config) => config.section<StorageConfig>().defaultDisk,
      holds: 'uploads',
    )
```

The default disk is not checked on its own, since every project starts
with `FILESYSTEM_DISK=local` and many keep only scratch files there.
`APP_PROCESSES` alone warns of nothing: its processes share the machine,
and its disks. Use a disk the replicas share (`s3`, [S3](s3.md)), or name
a local disk whose directory every replica mounts (an NFS or EFS volume)
in `FILESYSTEM_SHARED_DISKS=public,local`. A disk of your own that is not
a `LocalDisk` is taken as shared. `APP_CLUSTERED=false` and
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true` silence the warning.

## Handler concurrency

Without a limit, a worker starts the handler of every request as soon as
`dart:io` hands it over. When the handlers wait on the same database, hundreds of them are
then in progress together, and each keeps what it has loaded (rows, models,
the response it is building) alive until its turn at the database comes
round. The garbage collector goes over that memory again and again, and the
worker answers fewer requests a second the more connections it serves.

`HTTP_MAX_CONCURRENCY=N` (`serve --max-concurrency=N`) lets one worker run
the handlers of at most N requests at once: the middleware, the route and
the controller. A request beyond that waits its turn, in the order the
requests arrived, before its handler has loaded anything. The turn is given
back when the handler has returned its response or thrown, before the
response is written and before `terminate()` runs, so a client that reads
slowly, a streamed or SSE response (which a
[silent MCP call](mcp.md#clients-of-2026-07-28) becomes after five seconds)
and an open WebSocket hold none. A
request body is read by the handler, so a client that *sends* slowly does
hold a turn, until its body has arrived or `HTTP_REQUEST_TIMEOUT` ends the
handler: put a proxy that buffers request bodies in front of a server that
takes uploads from the internet (nginx does by default). The timeout
covers the route's middleware and its controller: a global middleware of
your own that reads the body, or waits on anything else, holds a turn with
no timeout. The health probes, `/metrics` and a broadcast published through
the Reverb API never wait. The limit is per worker, as the
[load shedding](#load-shedding) limits are.

Unless you set it, each worker chooses its own limit, and has none while a
limit is not worth having ([`auto`](#letting-the-worker-choose-auto), below).
`HTTP_MAX_CONCURRENCY=0` or `off` turns it off: every handler then starts at
once. Code that builds `ServeOptions` with its constructor (tests,
`daravel_test`) gets no limit unless it names one.

Measured with the Chirper API of `bench/chirper` (one worker on one core,
MySQL 8.4 with its pool of 10, k6 in a closed loop for 15 seconds on its
reads: 80% pages of the index, 20% single chirps; load shedding off, three
runs without a limit and with 16, on a shared machine), in requests
answered a second:

| connections | no limit | `HTTP_MAX_CONCURRENCY=16` | `8` | `32` |
| --- | --- | --- | --- | --- |
| 64 | 2 186, 2 179, 2 185 | 2 349, 2 346, 2 345 | 2 366 | 2 283 |
| 128 | 1 511, 1 520, 1 525 | 2 206, 2 214, 2 214 | 2 241 | 2 162 |
| 400 | 1 328, 1 324, 1 321 | 2 058, 2 061, 2 066 | 2 104 | 2 016 |

At 400 connections the p99 went from 362 to 365 ms down to 207 to 209 ms,
and the worker's memory from 62 to 78 MiB down to 48 and 49 MiB. A larger
young generation of the Dart VM instead of the limit
(`DART_VM_OPTIONS=--new_gen_semi_max_size=64`) gave 2 296, 2 086 and 1 393
for 32 to 56 MiB more memory, and added 1 to 2% to the limit (2 369,
2 249, 2 089) for 24 to 32 MiB: the limit is the setting to reach for.

Choosing N: between 8 and 32 the result barely moved in that test, and 16
is a reasonable start for a worker whose handlers mostly wait on its own
database. A handler that waits long on something outside the worker (a slow
HTTP API, long polling) holds its turn while it waits, so an application
with such routes sets the limit to the number of those waits it wants at
once, or lets the worker choose: that is why the default is `auto` and not a
number. Measure with your own load before you fix one.

A request that waits for its turn counts as in flight, so
`HTTP_MAX_IN_FLIGHT` bounds how many may wait, and `HTTP_MAX_QUEUE_DELAY`
(500 ms in production) for how long: a new request is refused when [the line
it finds](#the-line-a-request-finds) would keep it waiting longer than that;
the warning then names `HTTP_MAX_CONCURRENCY`. The requests already in line
stay there, except in a storm once they have waited half as long again.
Outside production the delay limit is off, and `HTTP_MAX_IN_FLIGHT` is off
unless set: then nothing bounds the line but the open connections. `HTTP_REQUEST_TIMEOUT`
starts when the handler does, and a request waits for as long as the
handlers before it take. With a number that also holds while the server
drains; with `auto` the whole line starts then, for nothing is behind it,
unless the server stops in a storm. A handler the timeout cuts off gives its turn back while
what it was doing goes on, so behind a service that does not answer more
than N can be at work. A client that gives up while its request waits is
not noticed: the handler still runs when its turn comes, as it would have
without the limit. On `/metrics`, `http_requests_in_flight` and
`http_request_duration_seconds` count and time the handlers that run:
requests that wait are in neither, and the access log's time includes the
wait. `http_requests_waiting{worker="..."}` is the number that wait for a
turn right now, and `http_handler_limit{worker="..."}` the limit the worker
applies (with `auto`, the one it chose: 65536 while it holds nobody back); a
worker without a limit has
neither series.

### Letting the worker choose: `auto`

`HTTP_MAX_CONCURRENCY=auto` (`serve --max-concurrency=auto`), the default,
lets each worker set N itself. It starts without a limit in effect, and holds requests
back only while that is worth something: while its handlers queue for the
connections of a busy database pool. The worker looks every 5 ms at how many
handlers wait for a connection, and decides every 50 ms.

- **The limit comes down** when a pool is busy (it hands out at least 1 000
  connections a second, or is asked for as many while each comes back within
  100 ms, and stays busy until that falls below 500) and more
  than two handlers waited for it at every look. The handlers that wait then
  only hold what they loaded. In one step the limit becomes the number of
  handlers that did not wait for that pool, or its size when that is more,
  and two, so that a handler is ready whenever a connection is given back.
  No handler at work is cut off: the worker lets fewer in until enough of
  them are done.
- **The limit goes away** when no handler has waited for a busy pool for a
  second. Before that it doubles when requests waited for a turn at every
  look and the pool had no queue for a moment.
- **A handler that runs query after query goes on without a turn.** One that
  was given a connection 100 times (for a query, or for a whole
  transaction), as an export is, would keep its turn for long. It gives it up to the next in line, and what it waits for from then
  on no longer brings the limit down.
- **The time in line alone refuses nobody, as long as nobody comes on top.**
  With a number, it counts as queue delay. Under a limit the worker chose
  itself, a line that gets longer than it was is more than the worker can do,
  and [refuses](#the-line-a-request-finds). Of one that does not, what counts
  is how long a query would wait for a connection if everybody in line had
  been let in, so [load shedding](#load-shedding) starts about where it does
  without a limit: a request with many queries waits longer in line than any
  of them
  would. The worker counts everybody in line as if they wanted a connection:
  where many of them run no query, it can refuse requests that would be
  answered without a limit. At an upper bound of your own the time in line
  counts, as with a number.

So a worker that waits on other services, on slow queries or on a database
that does not answer runs as it does without a limit, and so does one that
uses SQLite or no database: a pool that hardly hands out connections is no
reason to hold a request back. Slow handlers can delay others where a busy
pool has brought the limit down already, or where they fill an upper bound
of your own. How late the event loop is plays no part.

With a limit in effect it is between 4 and 65 536, and
`HTTP_MAX_CONCURRENCY=auto:8-64` sets bounds of your own: the upper one is
then a limit that always holds, also for the handlers that gave up their
turn. A worker logs the first change of its
limit at info level, and after that at most one line a minute, when the
limit has doubled or halved. In Dart it is
`ServeOptions(concurrency: HandlerConcurrency.auto())`.

Measured as above, with load shedding at its production default of 500 ms
and 12 seconds a run, runs of 16 and of `auto` taken in turns. The pages of
60 and 200 queries are the exception to both (below the table), and the
pool of 50 ran without a 16:

| load, requests a second | `HTTP_MAX_CONCURRENCY=16` | `auto` | no limit |
| --- | --- | --- | --- |
| Chirper reads, 64 connections | 2 260, 2 316, 2 290 | 2 266, 2 272, 2 288 | 2 119 |
| the same, 128 connections | 2 167, 2 160, 2 172 | 2 157, 2 151, 2 163 | 1 477 |
| the same, 400 connections | 2 049, 2 069, 2 051 | 2 014, 2 015, 2 008 | 1 305 |
| the same, 400 connections, two workers on two cores | 2 985, 2 993 | 3 004, 2 982 | 1 933, 1 882 |
| the same, 400 connections, a pool of 50 | | 1 722 | 1 239 |
| a page with 20 queries, 64 connections | 859, 878 | 855, 854 | 715, 735 |
| the same page, 400 connections | 853, 856 | 839, 825 | 653, 642 |
| a page with 60 queries, 400 connections | 99.9% refused | 256, 256 | 228, 226 |
| a page with 200 queries, 64 connections | 76% refused | 84, 83 | 81, 82 |

The pages of 60 and 200 queries were measured later, in runs of 15 seconds;
the 16 of both and the page of 60 without a limit come from a build before
the last change to what `auto` counts as queue delay. On the Chirper reads and the page of 20
queries `auto` brought the limit down to 12 once (52 with the pool of 50)
and it stayed there for the rest of the run. Over 60 seconds it answered 2 037 a
second at 400 connections, next to 2 051 with 16: a load starts without a
limit, and that start weighs less in a longer run. The worker's memory at
400 connections on the Chirper reads was 49 to 50 MiB, as with 16 (84 MiB
without a limit).

Where a limit does not help, with one worker:

| load | measured | `auto` | no limit | `16` |
| --- | --- | --- | --- | --- |
| 50 clients on a route that waits 2 seconds on another service, 200 quick requests a second | quick requests: p99 after the first 2 seconds, longest of all | 0.6 ms, 13 ms | 0.5 ms, 23 ms | 5.9 s, 6.0 s, with 99.8% of all requests refused |
| 80 requests at once that each wait 10 ms on another service | median | 17 ms | 17 ms | 34 ms |
| two queries of 50 ms in every request, 200 connections, load shedding off | requests a second | 99 | 99 | 98 |
| 20 clients on an export of 4 000 queries, 100 quick requests and 100 reads a second | quick requests: p99, longest | 6.5 ms, 62 ms | 1.2 ms, 19 ms | 80% refused |
| the same, with 500 quick requests and 500 reads a second | quick requests: p99, longest | 56 ms, 110 ms | 3.1 ms, 29 ms | |
| 20 clients on the export, 64 connections on the Chirper reads | reads a second | 1 276, 1 281 | 1 596, 1 591 | 92% refused |
| the same, 400 connections | reads a second | 1 177, 1 187 | 1 087, 1 079 | 99% refused |
| 100 clients on the route of 2 seconds, 400 connections on the Chirper reads | requests a second | 1 740, 1 730 | 1 250, 1 344 | |
| 300 clients on the route of 2 seconds, 400 connections on the Chirper reads | requests a second | 1 771 to 1 845 | 1 276 to 1 307 | |

What to know about it:

- **A request that needs no database waits with the others while the pool is
  busy and has a queue.** The line is one line, in the order of arrival: the
  worker cannot know what a request will need before its handler runs. Next
  to 400 connections on the Chirper reads, 200 requests a second that run no
  query took 206 ms (the median) with `auto`, 197 ms with 16 and 2.5 ms
  without a limit, while the reads went from 1 252 to 1 856 a second. Turn
  the limit off for a worker whose requests without a query must be quick
  while its database is at full load, or serve them from workers of their
  own.
- **Exports that start together hold the others back until each was given a
  connection 100 times**, once for a query or for a whole transaction. Those are the 62 and the 110 ms above, where 20
  started at once every 3.4 to 4.1 seconds. With 40 of them, the p99 of the
  quick requests was 166 ms and the longest took 286 ms (1.3 and 15 ms
  without a limit). The waits add up: beside exports, slow handlers and
  heavy pages at once, a quick request can be in line for longer than any
  of them alone would keep it there.
- **Exports get a larger share of the pool than without a limit.** They go
  on without a turn and ask for connections as often as they like, while the
  limit keeps the number of the others small. Next to 64 connections on the
  Chirper reads, the exports of 20 clients took 8.6 seconds (the median), 17.2 without a
  limit, and the reads lost a fifth. Put long exports in a queued job, whose worker has
  a pool of its own.
- **A page that takes more than about 100 connections gains little**: its
  handler gives up its turn before it is done, so many of them are at work at once,
  as without a limit.
- **More requests than the worker can answer, for long, still end in
  refusals or timeouts**. These numbers are from before a line that gets
  longer refused anybody, which it now does with `auto` as with a number. With 3 500 Chirper reads
  a second arriving it answered 1 682 and 1 714 a second in 1.6 seconds (the
  median), 1 093 and 1 097 in 1.8 to 1.9 without a limit, and 1 707 and
  1 712 in 0.5 with 16. With 400 a second of the page of 60 queries, 155 to
  161 a second were answered within the 10 seconds a client waited, 24 and
  25 without a limit, and 228 and 232 with 16. Set a number, or
  `HTTP_MAX_IN_FLIGHT`, where a quick refusal is worth more to you than a
  late answer.
- **Slow handlers beside a busy database make the limit move.** In the last
  two rows it came and went, because the slow handlers fill it and the line
  then has to be let in. They waited in that line too: the median of the
  whole request went from 2.0 to 2.2 seconds. The worker's memory was 53 to 123 MiB, and
  64 to 92 MiB without a limit.
- **A load in bursts starts without a limit each time**, when the worker had
  nothing to do for a second in between. Five bursts of 400 clients with two
  requests each, 3 seconds apart, had medians of 103 to 190 ms, 87 to 173 ms
  with 16 and 133 to 287 ms without a limit.
- **A database driver of your own** has to say when a query waits for a
  connection (`ConnectionWaits`), as those of PostgreSQL and MySQL do.
  Without it `auto` sees a worker that never waits, and sets no limit.
- **Each worker finds its own limit**: under a supervisor they can differ.

## Load shedding

Without a limit, an overloaded worker accepts every connection `dart:io`
hands it and answers them later and later, until every client times out at
once. Two per-worker limits refuse a request at once instead, with
`503 Service Unavailable`, `Retry-After` and a JSON body, before routing,
middleware or a request scope run (with one exception, a [pool that hands
out nothing](#a-pool-that-hands-out-nothing)). `Retry-After` is 1, 2 or 3 seconds in
turn, so the clients refused in one second do not all return in the same
later one. A request without a body keeps its keep-alive connection, and on
`dart:io` so does one whose whole body came with its head; one whose body is
still on its way has it closed. The health
probes (`/up`, `/up/ready`) are never refused, so a worker under load is not
restarted for being busy, and neither is `/metrics` when it is served
(`METRICS_ENABLED`), so the refusals can be scraped while they happen.
Nor is a broadcast another server publishes through this one's Reverb API
(`POST /apps/{id}/events` and `/batch_events`): its sender would fail with
it.

`HTTP_MAX_QUEUE_DELAY` is `500ms` in production (`APP_ENV=production`, or
`APP_ENV` unset) when it is not set or is empty, and off elsewhere, so a
debugger paused on a breakpoint does not shed the requests behind it.
`HTTP_MAX_IN_FLIGHT` is off unless set. An explicit value always wins, in
every environment: `HTTP_MAX_QUEUE_DELAY=0` or `off` (`serve
--max-queue-delay=off`) turns the limit off, and any other duration sets it.
Projects created by `dartisan new` leave it unset (a commented
`# HTTP_MAX_QUEUE_DELAY=500ms` in `.env.example`), so the default applies.
Code that builds `ServeOptions` with its constructor (tests,
`daravel_test`) gets no limit unless it names one; the default is
`ServeOptions.fromEnv`'s, which `serve` uses.

What the default does, measured with `bench/chirper-run` (Laravel's Chirper
API on one core with MySQL 8.4 and its pool of 10, behind the gzip proxy,
k6 ramping from 1 to 600 requests a second over 3 minutes; two runs each
and a third of the default with the two-interval rule, on a shared
machine). The worker saturated at about 260 requests a second. It ran
without a [handler limit](#handler-concurrency) (`HTTP_MAX_CONCURRENCY=0`).
Over the last 90 seconds (300 to 600 offered a second):

| | no limit (`HTTP_MAX_QUEUE_DELAY=0`) | default (500 ms) | `200ms` (one run) |
| --- | --- | --- | --- |
| answered `200` a second | 39, 46 | 213, 219, 225 | 219 |
| p50 / p99 of those, ms | 3 084 / 4 907, 3 015 / 4 940 | 1 246 / 1 974, 1 253 / 2 084, 1 386 / 2 187 | 630 / 1 344 |
| other answers | k6 timeouts (5 s) and proxy `502`s | `503` only | `503` only |
| highest memory, MiB | 352, 355 | 189, 195, 206 | 74 |

Below saturation the runs did not differ (no refusal, p99 28-31 ms, 4.8-5.0
ms of CPU a request). With bursts of 100 and of 200 requests sent at once
every 15 seconds on top of 100 a second (the burst of 200 took about 1.3 s
to clear), the default refused none; `200ms` refused 202 and 172 requests in
two runs with bursts of 200. A lower limit gives faster answers under
overload and refuses sooner in a burst: set it when that is the trade you
want.

- `HTTP_MAX_IN_FLIGHT=N` (`serve --max-in-flight=N`) caps the requests one
  worker handles at the same time. A slot is held until the response is
  written and `terminate()` (deferred work) has run; an upgraded WebSocket
  holds a socket, not a slot. This bounds requests that *wait*: a worker
  whose handlers await PostgreSQL, Redis or another service. It cannot see
  synchronous work: a handler that only touches SQLite or the CPU finishes
  inside one event-loop turn, so a second request is never in flight next to
  it, however long the queue in front of the worker grows. The [native
  engine](#native-http-engine-experimental) hands over many requests in one
  turn: those beyond the limit wait there for the next, and are refused if
  as many are in flight then, or if they have waited for too long (the next
  point).
- `HTTP_MAX_QUEUE_DELAY=500ms` (`serve --max-queue-delay=500ms`) refuses a
  request that would wait for its worker longer than that, but for a burst
  that is soon over ([who is refused](#a-burst-and-a-storm)). This is the
  limit that sees CPU-bound or SQLite work, which the in-flight limit
  cannot. It also refuses while queries wait that long for a pooled database
  connection (PostgreSQL, MySQL, MariaDB), or would if nobody were kept in
  line by [`HTTP_MAX_CONCURRENCY=auto`](#letting-the-worker-choose-auto): a
  worker whose handlers wait on the database keeps every request in flight
  while it waits for one of `DB_POOL_SIZE` connections, and its event loop
  does not fall behind, so that queue is measured where it forms. As CoDel
  does, the waits are read over 100 ms intervals (what `auto` adds is no
  measured wait and has [rules of its own](#the-line-a-request-finds)). The
  pool has a standing queue when even the shortest wait was over the limit
  in two intervals in a row, each with at least two waits. One query that
  got its connection sooner means there is no such queue. So does one slow
  checkout alone, such as a connection the pool had to open again: the wait
  includes the connect. Only waits a pooled driver measured count; SQLite
  has no pool and reports none. Below about 20 checkouts a second per worker
  the pool-wait signal is not used (an interval needs at least two waits);
  set `HTTP_MAX_IN_FLIGHT` to bound that case; a pool that hands out
  [nothing at all](#a-pool-that-hands-out-nothing) is seen without it.
  Measure its effect under your own load (`bench/` scenario 12). Under a
  supervisor each worker measures its own loop and pools, and with
  `APP_PROCESSES` each process reads the same setting for its own workers:
  the limit is per worker, never added up.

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
worker doing database work. `HTTP_MAX_QUEUE_DELAY` sees both a loop that
falls behind and queries that wait for a pooled connection, without
tuning to the pool or the hardware; the in-flight limit also bounds
requests that wait on something else (Redis, an HTTP API). Refusals
are counted in `http_requests_shed_total{worker="..."}` on `/metrics` (one
series per worker, as `http_requests_in_flight`) and logged as a
warning at most once a second, naming the limit that was hit; a steady
stream of them means the server needs more isolates or instances, not a
higher limit.

### A burst and a storm

Requests that come faster than a worker answers them wait. In a burst that is
over soon, and a `503` would only make the client come again. In a storm more
come than are answered meanwhile, and everybody would wait longer and longer. So
`HTTP_MAX_QUEUE_DELAY` tells them apart by how long it takes:

- Until somebody has been waiting, without a break, for three times the limit
  (1.5 seconds with the default), nobody is refused for it. A wait of less than
  a tenth of the limit (50 ms) is such a break: on a busy worker somebody waits
  for a few milliseconds at any moment.
- After that, as soon as one has to wait for longer than the limit, whoever
  comes is told right away: if those in line will take longer than the limit, it
  gets the `503`. So those who are served have waited for about as long as the
  limit says, and the others learn soon that they are not. Whoever is in line
  stays there, unless its turn comes after one and a half times the limit. All of
  this ends with the line, or with such a break.

A request has waited for as long as the worker was late when it read it, and
since then. A timer measures how late that is. It ticks every 5 ms while
requests are handled and for a few ticks after them, and not for a stream that
writes nothing just now (server-sent events), so a quiet worker does not wake up
for it. What a connection has waited in the kernel, because more came at once
than the worker accepts in a moment, nobody tells it.

While many requests wait, the worker begins a handful of them at a time, in the
order they came: as many as about 5 ms of work allow, by what the last ones
took. So a health check, a timer or the reply of a database waits for that
handful, and not for the whole line. On `dart:io` that begins once the worker is
50 ms late, and on the native engine with the ninth request that it reads in one
go. A handler that computes for a second still holds up everybody for that
second.

Refusing takes time as well. A client that asks again as soon as it has its
`503` (a load generator, a pool of workers, a retry without a pause) takes that
time from those who wait, and with enough of them a worker that told each at
once would do nothing else. So refusals have a share of the worker's time: all
of it while more and more requests are here, and less and less of it, down to a
sixth, while it is the same ones that come again. What does not fit into the
share is told later, in the order it came, and after a second and a half
whatever the share is.

### The line a request finds

Behind a [handler limit](#handler-concurrency) requests wait in line, and in
a storm that line is where the time goes. Whether a new request is refused
depends on the line it finds itself: how many are before it, times what a
turn took lately. If that makes more than `HTTP_MAX_QUEUE_DELAY`, it is
refused; the next one, after a few turns were given back, is let in. So who
is let in waits about as long as the limit says, and the worker stays busy.

What a turn takes is read only while all of them are taken, and once one is
free it is forgotten. So a request that finds a handler free, or nobody
before it, is never refused for a storm or a slow second before. When no turn
has come back for longer than one takes, the time the first in line has
waited counts as well.

A long line alone is no storm. A burst is answered one after the other, and a
fixed number of clients that each wait for their answer make the line no
longer than they are many. So a line may become as long again as it was when
the first turn came back: with a number, for as long as a request in it waits
no more than one and a half times the limit; with `auto`, however long that
takes. In a storm others come on top, and find the line longer than that: they
are refused, and each of them takes one place off that allowance, until the
line is no longer than the limit says. Once nothing is left of it, a request
that has waited one and a half times `HTTP_MAX_QUEUE_DELAY` for its turn gets
the `503` as well. Its handler has not run. Before, whoever is in line stays
there, and all of this ends with the line, once nobody is in it.

### A pool that hands out nothing

A database that is frozen, or so slow that every connection of the pool is
held, gives no wait to measure: nobody gets a connection. So the line for
the pool counts as well. When it has stood 200 ms longer than
`HTTP_MAX_QUEUE_DELAY`, at least as many wait as the pool has connections,
and one more would wait that long too, by the connections given since, a
request is refused as it asks for its first connection, with the same `503`
and `Retry-After`: a page that needs no
database is still served, and so are the health checks. The refusal comes
from the handler (`PoolExhaustedException`, as after
`DB_CONNECT_TIMEOUT`, only sooner), so it is an error in
`http_requests_total` and not one in `http_requests_shed_total`. The requests
that already waited when it began still wait for `DB_CONNECT_TIMEOUT` (10 s),
or with `HTTP_CANCEL_ON_TIMEOUT=enforce` until their own timeout, at which they
leave the line for the pool to those who are still waited for.
It ends when connections come back fast enough for the line there is, and
at once when nobody waits any more.

One user's slow report is not that, while its request is at work. A request is
refused only if the connections are held by different requests: when a single request was given more than half of the
last ones, as an export or a page that runs its queries at the same time is,
the others wait for it and are not refused. A pool of one connection
(`DB_POOL_SIZE=1`) cannot tell the two apart, and refuses nobody for it.

### What stays for the proxy

The server accepts up to 4096 connections ahead of what it reads (the
`backlog` of its port; Linux caps it at `net.core.somaxconn`, 4096 since
Linux 5.4 and 128 before: raise it there; macOS at `kern.ipc.somaxconn`, 128;
Windows shortens it without saying to what, and refuses who comes when it is
full). That is enough for refusals to
reach everybody in a storm at five times what a worker can do, except on
`dart:io` when each request comes on a connection of its own. What the server
cannot do for you:

- **A refusal is cheap, not free.** This is how many requests a second one
  worker on one core still answered with `200` in a storm of two, five and ten
  times what it can do. The handlers compute for 1 ms, so 1 000 would be all of
  its time (measured over 5 seconds on one to three of GitHub's machines):

  | | twice | five times | ten times |
  | --- | --- | --- | --- |
  | native engine, connections kept open | 940 | 870–930 | 760–830 |
  | native engine, a new connection each | 850 | 660 | 350 |
  | native engine, behind nginx | not measured | 850 | 630 |
  | `dart:io`, connections kept open | 810 | 560–810 | 200–560 |
  | `dart:io`, a new connection each | 470 | 310 | 340 |
  | `dart:io`, behind nginx | not measured | 430–720 | 230–400 |

  With handlers of 5 ms it was 90 % and more of what it can do, and on
  `dart:io` with a new connection each 88, 75 and 61 %. Limit the rate of each
  client in the proxy (`limit_req` in nginx, a rate limit module in Caddy):
  what it refuses costs the application nothing.
- **Connections.** Nothing limits how many are open (the native engine can,
  with `HTTP_NATIVE_MAX_CONNECTIONS`), and each holds memory and an open
  file. Limit them in the proxy (`limit_conn` in nginx), and
  let it keep its own connections to the server alive (`keepalive`): then a
  storm of new connections ends at the proxy.
- **New connections.** They cost a worker more than the requests on them. A
  proxy with `keepalive` sends few, until more requests wait at the server than
  it keeps connections idle (`keepalive 256` in the storms above). On `dart:io`
  a worker accepts them in portions, between its requests. What comes faster
  waits in the kernel, where the server does not see it and refuses nobody
  ([A burst and a storm](#a-burst-and-a-storm)): with a new connection for each
  request, one client in five had no answer within 5 seconds in the storms of
  five and of ten times the load. On connections kept open and behind nginx
  everybody had one at five times the load, and at ten times up to one in eight
  and up to one in three had none. On the native engine it was fewer than one
  in a thousand.

## Graceful shutdown and rolling deploys

On `SIGTERM` (or `Application.restart`, `reverb:restart`) the server
drains in this order:

1. `/up` and `/up/ready` answer `503`, so the load balancer or the
   platform stops sending new traffic here.
2. It takes in the connections that already wait in the kernel, for two
   seconds at most (half of `SHUTDOWN_TIMEOUT` if that is less), and stops
   accepting. A worker takes in up to 8,192, and no more than there are
   files for: a quarter of the limit (`ulimit -n`) stays free for the
   application. Whoever is left is reset. In a storm that can be thousands
   of requests. The oldest are served, as long as the server keeps up and
   half of the time that was left has not gone by. Once it had to refuse a
   request for `HTTP_MAX_QUEUE_DELAY` (other than one that came behind too
   many others), or that half is over, or no more time is left than it takes
   to refuse the others (reckoned from what it cost to accept their
   connections and from how late the event loop is), it starts none of them
   any more: all others get their `503` with `Retry-After` at once, also when
   the server could have served some of them later. The connections accepted
   just before, whose request is still on its way, are kept and answered, for
   up to `ServeOptions.drainGrace` (250 ms by default, bounded by
   `SHUTDOWN_TIMEOUT`). What has arrived by then is still read and answered,
   also on a machine that is late with it. If that is more than the server has
   time for, whoever still waits for the event loop when half of the time after
   `drainGrace` has gone by gets a `503` as well. One that waits for a handler
   already ([`HTTP_MAX_CONCURRENCY`](#handler-concurrency)) is not refused for
   that: it can still be started until `SHUTDOWN_TIMEOUT` is over.
3. Every response during the drain carries `Connection: close`, so a
   keep-alive client opens its next connection elsewhere instead of
   sending it on one about to close.
4. Requests in progress finish within `SHUTDOWN_TIMEOUT`; open WebSockets
   are told the server is going away (spread over `REVERB_DRAIN_SPREAD`
   for the Pusher server).
5. When `SHUTDOWN_TIMEOUT` is over, the connections that are left are
   closed. A request that still waits for a handler then
   ([`HTTP_MAX_CONCURRENCY`](#handler-concurrency)) is not started any more.

On `SIGTERM` the process ends when the last request in progress has been
answered and the embedded workers have stopped, both within
`SHUTDOWN_TIMEOUT`, so a deploy can wait up to that long for one slow
request or job (under a supervisor, `Application.restart` replaces only
the HTTP worker that asked): keep the
platform's stop timeout above it (see
[Operations](operations.md#graceful-shutdown)).

A `SIGTERM` that comes while the server still boots lets the provider
that is booting finish, then releases the ones before it as a stop does,
and the process ends with exit code 0. A boot that hangs is given
`SHUTDOWN_TIMEOUT` as well; then the process exits, with a warning. A
second signal ends it at once.

On Linux `SIGHUP` stops a server in the same way: a process gets it when its
terminal goes away. A server that was started to outlive the terminal
(`nohup`) goes on, and with `APP_PROCESSES` above 1 or `SERVER_SWAP=true` the
signal is the [swap](#swapping-to-a-new-release). On macOS it ends the process at once.

The exit code of a stop is 0, also when `SHUTDOWN_TIMEOUT` ended it. It is 1
when a worker isolate crashed while it drained (the line below has it among
`missing_workers`), or when a process of `APP_PROCESSES` ended with an error of
its own: whoever stopped the server learns that the stop was not a clean one.
systemd then shows the unit as failed, and does not start it again after a
`systemctl stop`.

With `SHUTDOWN_REPORT_FORCED=true` (off by default, since 1.36.0) the code is 13
when requests or jobs were cut off because `SHUTDOWN_TIMEOUT` was over:
connections the line below counts as lost in a stop that timed out, a worker, an
embedded worker or a process that had to be killed, a process that something
else ended by a signal (the system out of memory), one that a swap was replacing
and that crashed, or a scheduled task that the scheduler gave up. With
`APP_PROCESSES` or `SERVER_SWAP` it is the code of the supervisor when one of
its processes ended so in the stop. A clean stop stays 0, a crash 1 and the
memory limit 12; a second signal ends the server as before, and the drain of a
swap does not count, since the server goes on. A job that Horizon itself ended
at its own time limit is not seen.

systemd takes 13 for a failure as well: the unit is shown as failed after a
stop, and `Restart=on-failure` starts a server again that something other than
systemd stopped. `SuccessExitStatus=13` in the unit makes it a clean end again;
`systemctl show -p ExecMainStatus api` tells the code either way, until the
next start.

A connection made in the moment in which the listening socket closes is
reset, and a later one is refused: point the load balancer's health check at `/up/ready`
and give it time to take the server out of rotation before the signal
(Kubernetes: a short `preStop` sleep; systemd and Caddy: Caddy's active
health check). The server speaks plain HTTP; TLS is ended in front of it.

### What became of every connection

At the end of a stop the server writes one line that accounts for every
connection, with the numbers in its fields:

```text
Server stopped: open 812, accepted 96: answered 604, refused 41, lost 3
```

```json
{"engine": "io", "elapsed_ms": 1840, "timed_out": false,
 "open": 812, "accepted": 96,
 "answered": 604, "refused": 41, "idle_closed": 230, "never_used": 18,
 "gone": 9, "upgraded": 3,
 "dropped_waiting": 0, "dropped_unread": 3, "dropped_handling": 0,
 "write_failed": 0, "unresolved": 0,
 "workers": 4, "missing_workers": []}
```

It is an `info` line when nothing was lost and a `warning` otherwise. With
several isolates the supervisor writes it for all of them together; with
[several processes](#several-processes) each process writes its own. A
worker that is restarted alone (a rolling restart, `reverb:restart`) has a
line of its own, `Worker 1 stopped: …`.

`open` is how many connections were open when the stop began, `accepted` how
many came after that. Each of them ends as exactly one of these, by its last
request, so on `dart:io` the two together are the sum of the rest:

| Field | The connection | Lost? |
|---|---|---|
| `answered` | got its last answer whole, whatever its status | no |
| `refused` | got the server's own `503` with `Retry-After`, whole | no |
| `idle_closed` | had been used, and waited for its next request | no |
| `never_used` | had been opened ahead, as browsers and proxies do, and nothing was ever sent on it | no |
| `gone` | was ended by the client, or sent what is no HTTP | no |
| `upgraded` | had become a WebSocket | no |
| `dropped_waiting` | was accepted, and closed before the server began to read it | yes |
| `dropped_unread` | was closed before the server took its request up: only a part had come, or it waited behind an answer that did not say it was the last, or nothing had come and the server had no time to look | perhaps |
| `dropped_handling` | was closed while its request was handled, or waited for a handler | yes |
| `write_failed` | was closed in the middle of its answer: the time was over, the client left, or the body failed | yes |
| `unresolved` | was still open when the server ended, and nobody knows its end | perhaps |

`timed_out` says that `SHUTDOWN_TIMEOUT` ended the stop. `missing_workers`
names the workers that served and never reported: they were killed two seconds
after `SHUTDOWN_TIMEOUT`, or crashed, before their server had stopped. The
numbers are then those of the others only.

What to do when something was lost:

- **`dropped_handling`.** Handlers took longer than the stop had time for.
  Raise `SHUTDOWN_TIMEOUT` (and the platform's stop timeout with it), or move
  the slow work to a [queue](background.md#queues). The handler went on after its
  connection was closed, so the work may have been done although the client
  saw an error. After a stop with force this is what was asked for.
- **`dropped_waiting`.** More had connected than the stop could take in, or it
  was forced; on the native engine, the system watches no more sockets for
  this user (`fs.epoll.max_user_watches`). Take the server out of rotation before the signal
  (`SHUTDOWN_DRAIN_DELAY`, a `preStop` sleep), and raise `SHUTDOWN_TIMEOUT`.
- **`dropped_unread`.** Half a request, one that a client sent while it still
  got an answer from before the stop, or a connection that may have had one
  waiting: a stop that is forced, out of time or without a
  `ServeOptions.drainGrace` closes it without a look, and one whose handlers
  compute without pause cannot tell. Give the stop time and keep the grace. If
  it is always a few with neither, some client sends its requests in parts
  and never ends them.
- **`write_failed`.** With `timed_out`, clients that read too slowly, or
  streams that do not end by themselves: raise `SHUTDOWN_TIMEOUT`, or end the
  stream when the server stops. Without it, clients that left, a client that took
  nothing for a second of a refusal or of an answer to a body still on its way, or
  a body whose source failed, which has a warning of its own.
- **`missing_workers`.** Look for `Killing worker` or `exited unexpectedly`
  above the line. A worker that is killed without a report was blocked, mostly
  by a handler that computes without pause. One that was held by something the
  application left open, or by a statement that nobody answers, has reported.
- **`unresolved`.** On the native engine mostly refusals that were still on their
  way when the process ended: give the stop more time if there are many. On
  `dart:io` the stop waits for those, for a second at most.

Three things the line cannot tell. A request that arrives at the very moment
in which its connection is closed as `idle_closed` or `never_used` is not
seen; clients repeat such a request by themselves if it is safe. (On `dart:io`
only Linux tells what lies unread in the system. Elsewhere a request that came
while an answer was under way may be missed as well, and at a forced stop one on
a connection that is counted as idle.) An answer
counts once the operating system has all of it; whether the client read it,
only the client knows. And a connection that still waited in the kernel when
the port closed was never accepted, so it is in no number.

On the [native engine](#native-http-engine-experimental) it depends on the
library, and the line says `"unknown"` instead of a guess. Daravel's own core
tells everything, and looks into each connection as it closes it: there only
one with something in it is `dropped_unread`, at a forced stop too. What the
core refuses by itself (`400`, `408`, `431`) is `answered`, and so is a `503`
from before the stop that was still being sent when it began. `relic` tells
`answered`, `refused` and `upgraded`, and `dropped_handling` only when it is 0
and the stop ended by itself, in time. With it an answer counts when the
library was given all of it, so one that was still being sent when the time was
over is in `answered` and in `unresolved`. What the library refuses by itself
is in no number.

With `relic` the line ends with `lost unknown` when no loss is known: then
`info` does not mean that there was none. A `warning` there also means that
requests may have been cut off and nobody knows how many. When the native core
itself fails during a stop and starts anew, which it logs, it has lost its
connections: the line is a `warning`, and says `unknown` for all but perhaps
`open`.

## Native HTTP engine (experimental)

Daravel serves HTTP with `dart:io`. From 1.31 the package `daravel_native`
adds a second engine, experimental: a native library accepts the connections,
parses HTTP/1.1 and writes the responses in native code instead of `dart:io`
([what is inside](#what-is-inside)). Routing, middleware, the request scope,
body and header limits and the access log stay Daravel's. `dart:io` stays the
default, and the engine may change in a minor release while it is
experimental.

One setting is enough: `DARAVEL_ENGINE=native`. From 1.33 the native library
is [Daravel's own core](#daravels-own-core) where a build has it, and
`relic_native` elsewhere.

**Run it only behind a reverse proxy that frames request bodies again** (nginx
with `proxy_request_buffering on`, its default; Caddy; HAProxy), never with
clients connecting to it directly. The native library's request framing
differs from `dart:io`'s in ways a proxy in front may not share: the engine
refuses what it can recognise (below), but a proxy that passes a request's
bytes through unchanged could still read a request otherwise than the engine
does.

`dartisan install native` adds the package and registers it, which by hand is:

```yaml
# pubspec.yaml
dependencies:
  daravel_native: ^1.31.0
```

```dart
Application createApp() => Application.configure(basePath: '.')
    .withNativeEngine() // from package:daravel_native
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build      # dart build cli: bundles the library
DARAVEL_ENGINE=native build/server/bundle/bin/server
```

`DARAVEL_ENGINE` takes `io` (or nothing) for `dart:io` and `native` for this
engine. With `native`, short reads also share a database connection when the
pool is taken ([Database](database.md#short-reads-that-share-a-connection)).
Any other value, and `native` in an application without
`withNativeEngine()`, stops the start with an error that names the valid ones.
The server's first line says which one serves: `Daravel server listening on
http://0.0.0.0:8000 (native engine, experimental)`. As long as
`HTTP_NATIVE_BACKEND` is not set, the next line says which library the engine
took, and why. Build with `dart build
cli` (`dartisan build`) or run with `dart run`; `dart compile exe` refuses
packages with build hooks, and this one has one. Where `relic_native` is the
library, the server serves with `dart:io`, after one warning that says why,
when:

- the platform has no library: there is one for Linux (glibc 2.28 or newer; on
  arm64 Dart itself needs 2.34), macOS and Windows, each on x64 and arm64. Alpine (musl) and an older glibc
  are refused before the library is loaded; on another target (32-bit, another
  operating system) the library does not load, which is caught;
- the CPU lacks what the library is compiled for: on Linux, checked from
  `/proc/cpuinfo`, x86-64-v2 with AES, PCLMUL and AVX on x64, AES and SHA2 on
  arm64; on macOS x64, `hw.optional.avx1_0` and `hw.optional.aes`
  (`sysctlbyname`), so an x64 build under Rosetta 2 without AVX falls back; on
  Windows, AVX on x64 and the ARMv8 crypto extension on arm64
  (`IsProcessorFeaturePresent`). The AVX check needs Windows 10 2004 or later;
  older Windows (Windows Server 2016 and 2019 among them) falls back to
  `dart:io`. Windows has no feature for AES or PCLMUL, so a CPU with AVX but
  without AES-NI (some Core i3 of the Sandy Bridge and Ivy Bridge generations)
  passes the check, and the library then stops the process with an illegal
  instruction: on such a CPU, set `DARAVEL_ENGINE=io`. `dartisan doctor` says
  under "Native" whether the library loads on this machine and which engine
  the application would use.

`dartisan doctor` on a server that falls back prints:

```text
[note] Native: daravel_native 1.31.0 does not run on this machine
         glibc 2.17 is older than 2.28, which the native engine needs.
         Library: relic_native >=2.1.1 <2.2.0 (linux_x64, glibc 2.17). Experimental.
[note] Native: HTTP is served by dart:io, not by the native engine
         DARAVEL_ENGINE=native is set, and the server falls back for the reason above.
```

A fall back is a note: it does not fail `doctor --production`. Run it on the
machine that serves, in the build bundle: the machine that builds can have
another C library or CPU.

With `relic`, `APP_ISOLATES` isolates (up to 1024) share one native server on
the port. That server is not told when an isolate ends without closing (an
`OutOfMemoryError`, a stack overflow, a worker killed because its loop hung):
it goes on handing the lost worker its share of the new connections, which
nobody answers. So a server that loses a worker on `relic` says so at `error`,
drains the others and ends with exit code 1, where on `dart:io` and on
[Daravel's own core](#daravels-own-core) the supervisor replaces the worker
alone. Run it under something that starts it again
after a failure: systemd's `Restart=on-failure` (or `always`, as in the units
below), Docker's `--restart on-failure` or `unless-stopped` (`restart:` in
Compose), Kubernetes' `restartPolicy: Always`, or `APP_PROCESSES`. Without
one, the server stays down. Until it is back, every connection is refused:
`APP_PROCESSES=2` keeps one process up meanwhile
([What a lost isolate costs](#what-a-lost-isolate-costs)).

| Variable | Default | |
|---|---|---|
| `HTTP_NATIVE_BACKEND` | not set | The native library: `core` is [Daravel's own](#daravels-own-core), `relic` is `relic_native`. Not set, it is `core` where the build has its library, and `relic` elsewhere. |
| `HTTP_NATIVE_CHUNKED_BODIES` | `false` | For `relic` only. Takes request bodies in chunked transfer coding. Off, such a request is answered `411 Length Required` and its connection closed. Turn it on only behind a proxy that frames request bodies again (above), never with direct client access. |
| `HTTP_NATIVE_INLINE_BODY` | `1048576` | The largest request body read before the request reaches the route (never more than `HTTP_MAX_BODY`); `0` streams every body to the route. `core` reads ahead only what arrives with the head, and streams the rest of a body. |
| `HTTP_NATIVE_MAX_CONNECTIONS` | `0` | The most connections the engine keeps open at once: with `relic` in the whole process, with `core` in each isolate of `APP_ISOLATES`. `0` sets no cap. |
| `HTTP_NATIVE_SEND_TIMEOUT` | not set | For `core` only. How long, in seconds, a client may take nothing of its answer before it is disconnected. `0` = no limit. Not set, `HTTP_SEND_TIMEOUT` counts (300 seconds), as on `dart:io`. |

Not served with `relic`:

- WebSockets (the core serves them): a WebSocket handshake is answered `501`, with one warning.
  Serve WebSocket routes (`router.ws`) with `DARAVEL_ENGINE=io`.
  `dartisan reverb:start` serves with `dart:io` whatever `DARAVEL_ENGINE`
  says.
- `ServerEngine.acceptedConnections` stays 0.

The library of `relic` writes lines of its own to stderr, as plain text and not
through Daravel's log: `warning(zio): unexpected error: .PIPE (32) - please
file a bug report: ...` for some of the clients that break off their
connection. They are no fault of the application, and no setting turns them
off. In a run where 12 clients a second broke off it wrote about 3,000 an
hour, so limit that log. Under systemd 253 or newer,
`LogFilterPatterns=~^warning[(]zio[)]:` in the unit's `[Service]` section
drops only these lines; on an older one, `SystemMaxUse=` in `journald.conf`
bounds the whole journal. With Docker's `json-file` driver, which keeps
everything by default, set `--log-opt max-size=10m --log-opt max-file=3`
(`logging:` in Compose).

On this engine the Dart heap of a server under steady load can climb for about
half an hour after the start, until its first full collection, and then stays
level: that is not a leak. In a run of two hours with two isolates per process
it went from 42 to 71 MB in 35 minutes, then back to 42 MB, where it stayed.

In a container with a small memory limit, start the server on this engine with
`MALLOC_ARENA_MAX=1` in the environment of the process (not in `.env`: glibc
reads it at the start). The threads of the native library then share one arena
of glibc, not the four or more that Daravel asks for. At a moderate load of
505 requests/s the server was measured to be as fast as without it; at full
load, where the threads would wait for one another, it has not been measured.

### What it saves

Measured with `relic`. The CPU time of the server process per request, for the same AOT build on
both engines. The page is the timeline of a sample application (Eloquent
with relations, JSON); the last row is a route that only returns a short
JSON body. The `dart:io` column is the median, the others are the median
difference of the pairs with its 95% interval. "A/A" is `dart:io` measured
against itself, so it shows the noise:

| Route | Requests at once | `dart:io` | A/A | native |
|---|---|---|---|---|
| Page, MySQL | 16 | 557 µs | +0.8% (-0.6 to +1.4) | -10.9% (-12.7 to -9.7) |
| Page, PostgreSQL | 16 | 871 µs | +0.3% (-1.6 to +2.0) | -4.3% (-6.2 to -3.2) |
| Page, MySQL | 1 | 678 µs | +2.3% (-2.3 to +5.5) | -0.1% (-1.9 to +4.5) |
| Short JSON, no database | 16 | 77 µs | -1.5% (-2.6 to +0.9) | -57.9% (-59.0 to -56.7) |

The engine saves some 40 to 60 µs a request under load, and nothing that could
be measured when requests come one at a time. That is much for a route that
does almost nothing and little for a page that queries a database: measure
your own application before you choose it. Measured in December 2026 with
version 2.1.1 of the native library and Dart 3.14.2 on Linux x64, one isolate
on one core, keep-alive connections without a proxy, 30 to 40 interleaved
pairs, on a machine that did other work too. Latency and other platforms were
not measured.

### What differs from dart:io

This is the list for `relic`; that of the core is [below](#daravels-own-core).
The same application gives the same responses on both engines, and what
Daravel does around a request holds on both: cancelling its work at the
timeout (`HTTP_CANCEL_ON_TIMEOUT=enforce`), idempotent routes, the memory
limits and the `SIGHUP` swap of `APP_PROCESSES` (with one gap, "The start"
below). These are the differences on the wire, as the tests of `packages/daravel_native`
and probes of both engines found them:

- **Request framing.** A request whose transfer coding does not end in
  `chunked`, names `chunked` twice, or comes with a `Content-Length` or on
  HTTP/1.0, and a `Content-Length` that is not plain digits, is 2^53 or more,
  or is there more than once, is refused with `400` and its connection
  closed. `dart:io` refuses most of them too, as a rule by closing the
  connection without an answer. A chunked body is refused with `411` unless
  `HTTP_NATIVE_CHUNKED_BODIES` is on.
- **Header limits.** The native library refuses a request head (the request
  line and the header fields) over 16 KiB, or with more than 128 fields,
  itself: `431` with no body, the connection closed, no log line, not counted.
  Below that, `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADER_LINE_BYTES` and
  `HTTP_MAX_HEADERS` apply as on `dart:io`, with Daravel's JSON `431` and its
  log line; a limit set higher has no effect past that.
- **Load shedding and the handler limit.** `HTTP_MAX_IN_FLIGHT`,
  `HTTP_MAX_QUEUE_DELAY` and `HTTP_MAX_CONCURRENCY` apply as on `dart:io`,
  from the moment the native library hands a request over: one whose body (up
  to 1 MiB) still arrives is not in flight yet, and a refused one has had its
  body read. The native library hands over all it has read in one go, and Daravel
  begins them a handful at a time ([A burst and a
  storm](#a-burst-and-a-storm)).
- **Requests the native library cannot read** get a `400` of its own, without
  Daravel's JSON body and without a log line, where `dart:io` routes them or
  answers with Daravel's `400`:
  - a method other than the nine standard ones (`GET`, `HEAD`, `POST`,
    `PUT`, `DELETE`, `PATCH`, `OPTIONS`, `TRACE`, `CONNECT`), and a method
    not in capitals (`get`, `PURGE`, `QUERY`): an empty `400`, and the
    connection closes;
  - a head that does not parse (a NUL byte in a field, two
    `Content-Type` fields, a byte past ASCII in the target, `/é` for
    `/%C3%A9`): an empty `400`, and the connection closes;
  - more than one `Host` field, also when they are equal: the same;
  - no `Host` field on HTTP/1.1, also with an absolute target: the same.
    `dart:io` serves it under the address it listens on, so a health check
    that speaks HTTP/1.1 has to send `Host` here (on HTTP/1.0 it may leave it
    out);
  - lines that end with LF alone: the same;
  - a `Host` that is empty, has an empty port (`app.example:`) or is no
    `host[:port]`, a target with a user name (`http://user@host/`) or a
    `#fragment`, `OPTIONS *`, a target in authority form (`CONNECT
    host:443`), a path or query whose `%` escapes are not UTF-8
    (`?q=%FF`), and a `Content-Type` that does not parse on a request with
    a body: `400 Bad Request` in plain text. This `400` keeps the
    connection open, and the next request on it is answered, unless more
    than 4 MiB of a body, or any of a chunked one, is still to come: then
    the connection closes.
- **`Expect`.** `Expect: 100-continue` is answered `100 Continue` by the
  native library before the route runs, so also when the route then refuses
  the body (a `404`, a `413` for a length declared over `HTTP_MAX_BODY`): the
  client starts sending it, and gets the answer while it does. `dart:io` sends
  none, and the client sends its body after a short wait. Any other `Expect`
  gets a `417` and the connection closes, where `dart:io` routes the request.
- **Request bodies.** A body up to 1 MiB (`HTTP_NATIVE_INLINE_BODY`, or
  `HTTP_MAX_BODY` when lower) is read whole before the request reaches the
  route; `dart:io` hands the request over at once. While it arrives no route
  runs, so a client that goes away mid-body leaves no log line, and a client
  that stops sending gets `408` once `HTTP_REQUEST_TIMEOUT` passes without a
  byte. That timeout bounds each wait, not the whole body: a client that sends
  a byte now and then holds its connection and up to 1 MiB of memory for as
  long as it goes on. The proxy in front bounds that (nginx
  `client_body_timeout`, and its buffering of the body). A larger body, or a
  chunked one, streams to the route in pieces of 64 KiB, or less once it ends:
  a route that reads a body as it arrives sees nothing of the first 64 KiB
  before they are complete. `HTTP_MAX_BODY` refuses it with `413` as on
  `dart:io`. A body declared over `HTTP_MAX_BODY` is refused with `413` when
  the route reads it, before a byte of it is read, and the connection closes. A
  body left unread does not hold the answer up, as on `dart:io`: once the
  answer is written, what the client still sends is read and thrown away for
  up to a second, and the connection closes. Two limits on this engine. While
  it writes the answer, the native library reads no more of the body: a client
  that reads nothing before it has sent everything does not get an answer
  larger than the socket buffers, and is cut off after 30 seconds. And a drain
  that ends within that second closes the connection at once, so a client
  still sending can get a reset instead of the answer.
- **A chunked body that does not decode** (with `HTTP_NATIVE_CHUNKED_BODIES`
  on) fails the route's read as on `dart:io`: a `400` (`Malformed request
  body.`), and the connection closes. That `400` reaches the client, where
  `dart:io` closes the connection without an answer. The native library
  reports a client that goes away in the middle of a chunked body the same
  way, so it is logged with that `400` too, where `dart:io` logs `499`.
- **Responses.** The native library adds a `Date` field, writes the fields in
  an order of its own and uses its own reason phrases (`418` has none,
  `dart:io` writes `Status 418`). It answers an HTTP/1.0 request with
  `HTTP/1.1`; one that asks for `Connection: keep-alive` keeps its connection,
  any other is answered with `Connection: close`, where `dart:io` answers
  `HTTP/1.0` and closes. A streamed answer to HTTP/1.0 has no end but that of
  the connection: one that breaks half way ends in order here, and its client
  takes the part for the whole. `dart:io` resets the connection then, except
  on Windows. `Content-Type` goes out as the response has it, as on
  `dart:io`. A response field value with a control character is an error of
  the route, answered with a `500`, as on `dart:io`; DEL is one of them here,
  where `dart:io` sends it. A body longer or shorter than its
  `Content-Length` is a failed write: logged, counted, and the connection is
  dropped (the engine answers a plain `500` instead when the request has a
  streamed body the route left unread). A response body held in memory (text,
  JSON) is handed to the native library whole, so a client that resets the
  connection before reading it is not a failed write; `dart:io` counts it as
  one.
- **Timeouts.** The native library gives a client 10 seconds to send the
  request head (`408` past it). `ServeOptions.idleTimeout` closes idle
  keep-alive connections as on `dart:io`.
- **Timers.** When an isolate has no request left to start, the native library
  may hold it to wait for the next one: for up to 0.1 ms, or up to 1 ms as
  long as the longer waits take no more than about an eighth of the time. A
  timer, a job of an embedded queue worker or a message from another isolate
  can be late by that much.
- **The start.** The native library listens a moment before it can hand a
  connection to an isolate, and closes one that arrives in between without an
  answer; `dart:io` keeps it waiting. A client that dials a server while it
  starts can get that instead of a refused connection. In a `SIGHUP` swap a
  proxy that lists the ports of the new processes can dial them at that
  moment: nginx goes on to the next process with a `GET`, but by default not
  with a `POST` it has sent, which then fails with `502`.
- **The drain.** On `SIGTERM` the native library keeps accepting during
  `SHUTDOWN_DRAIN_DELAY` and `drainGrace` (every response carries `Connection:
  close`), then stops accepting and closes idle connections; a request that
  arrives on a connection still open after that gets a `503` of the native
  library's. A connection accepted near the end of the grace whose request the
  native library has not read yet is closed without an answer: its client sees
  the connection close before a response, which a client that retries an
  idempotent request takes as a reason to retry. `dart:io` stops accepting
  first. `/up/ready` answers `503` from the start of the drain on both, so
  point the load balancer at it as above. The line at the end of the stop has
  [`unknown`](#what-became-of-every-connection) where the library does not say.
- **Logs.** The log lines of the server inside the engine are dropped: they
  name the path and query, which may carry a signed URL's signature. The
  application's `print` goes where it goes on `dart:io`. The native library
  writes to standard error itself, past the logger and its format: a client
  that resets its connection can leave a line such as `warning(zio):
  unexpected error: .PIPE (32)`, which asks for nothing.

### Daravel's own core

The core is a native library that Daravel writes itself. It reads and writes
HTTP/1.1 and carries the plain TCP connections of the MySQL, MariaDB,
PostgreSQL and Redis clients on the same event loop, on Linux also those to a
database over its [Unix socket](database.md#a-database-on-the-same-machine).
Connections with TLS stay with `dart:io`. WebSockets work on it.

It is experimental, like the engine: little used so far, and what it answers
may change in a minor release. `HTTP_NATIVE_BACKEND=relic` and a restart go
back to `relic_native`, `DARAVEL_ENGINE=io` to `dart:io`, both without a new
build.

`dart build cli` and `dart run` fetch the released library of the platform
once, from Daravel's releases on GitHub, through the proxy that `HTTPS_PROXY`
names if there is one, and keep it for the builds after it. A file with
another SHA-256 than the one in the package stops the build. A fetch that
fails is a warning: the build goes on without the library, the server runs on
`relic_native`, and the next build tries again. Where every fetch waits for a
network that does not answer (5 seconds for the connection), `core: false`
ends that. The libraries are for Linux with glibc 2.28 or newer and for macOS,
on x64 and arm64; elsewhere, on Windows for example, `relic_native` serves.

The `pubspec.yaml` of the application (in a pub workspace, that of its root:
`dart` reads the setting nowhere else) can say otherwise:

```yaml
# pubspec.yaml
hooks:
  user_defines:
    daravel_native:
      core: true
```

| | |
|---|---|
| not set | Fetches the library; a build that cannot goes on without it. |
| `core: true` | The same, but a fetch that fails stops the build: for a CI that must not ship a server without the core. |
| `core: false` | Fetches nothing. The build has no library of the core. |
| `core_lib: path/to/libdaravel_native.so` | Takes a library you built yourself from `packages/daravel_native/native`, and checks nothing. |

A server without the library runs on `relic_native`, and says at its start why.
With `HTTP_NATIVE_BACKEND=core` it warns once and serves with `dart:io`
instead. `dartisan doctor` says the same before.

The core is closer to `dart:io` than `relic` is: request bodies, unusual
methods and the `HTTP_MAX_*` limits behave as there, and like `dart:io` it refuses a trailer after a chunked body and an
empty line before a request. `HTTP_NATIVE_CHUNKED_BODIES` does not apply to
it: it takes a chunked body as `dart:io` does. A worker isolate that is lost
is replaced as there: its connections close, and the others serve on, on the
same port. `HTTP_NATIVE_MAX_CONNECTIONS` counts WebSockets too, and each
isolate for itself. What it does otherwise, on purpose:

- **It refuses more requests.** `400`, and the connection closes, where
  `dart:io` serves the request: no `Host` field on HTTP/1.1; a field continued
  on the next line; a line of the head that ends with LF alone; a target that
  is a whole URL (`GET http://a/ HTTP/1.1`) of another host or port than `Host`
  names, with a user in it, or of another scheme than `http` and `https`; a
  byte past ASCII in the target (`/é` for `/%C3%A9`); a list in `Transfer-Encoding` with an empty element; chunks on HTTP/1.0. Two
  readers of such a request can disagree on what it says, which is how a
  request is smuggled past a proxy. A health check that speaks HTTP/1.1 has to
  send `Host`.
- **What it refuses itself does not reach the application**: such a `400`, the
  `408` for a head that does not arrive within `HTTP_REQUEST_TIMEOUT`, and the
  `431` for a head far over the limits have no log line and are not counted.
- **`Expect: 100-continue` is answered** with `100 Continue` when the route
  begins to read the body, so a request that is refused before that (a `404`, a
  `413` for the declared length) gets only its answer. `dart:io` sends none, and
  the client sends its body after a short wait.
- **An answer does not wait for a body** that the route did not read. `dart:io`
  gives a body of up to 256 KiB at most a second to arrive, and answers then.
- **A client that sends nothing of a request body** for `HTTP_REQUEST_TIMEOUT`
  gets a `408`, also when the route has a longer timeout or none. After that,
  or after a chunk that makes no sense, a handler has once more as long to
  answer before the connection closes.
- **A client that takes nothing of its answer** for `HTTP_NATIVE_SEND_TIMEOUT`,
  or without that for `HTTP_SEND_TIMEOUT` (300 seconds), is disconnected. A
  system may confirm megabytes at a time, so with 300 seconds that can also be
  a client that takes [less than about 7 KB a second](configuration.md).
  `dart:io` does the same after `HTTP_SEND_TIMEOUT` on Linux, by the bytes
  that arrived, and waits for such a client elsewhere, where the system does
  not tell. It closes the connection of a client of
  `Response.sse` that was [cut off for being slow](responses.md) after 30
  seconds.
- **After a `413` the connection closes**, always.
- **`Connection: upgrade` changes nothing about the body.** A request that asks
  for an upgrade the route does not make is read like any other, and the
  connection goes on. `dart:io` does the same for any protocol but
  `websocket`, and the route does not see the word `upgrade` in `Connection`;
  for `websocket` it gives the route no body, answers and closes.
- **The connection goes on** after a request of HTTP/1.0 with `Connection:
  keep-alive`, and after a chunked body that came with its head and that the
  route did not read. `dart:io` closes it.
- **The limit on the head** (`HTTP_MAX_HEADER_BYTES`) counts a target that is a
  whole URL without its scheme and host. `dart:io` counts a head without the
  `upgrade` it ignores (256 bytes at most).
- **A response held in memory counts as sent** once the core has it, so a
  client that leaves before it read the answer is not a failed write.
- **New connections are taken in soon.** The core takes in up to 256 of them at
  each turn of the event loop, `dart:io` a few. So in a storm they wait in the
  server and not in the queue of the kernel, and it takes less to refuse them.
- **Two servers of one user can listen on one port** (Linux), and then share
  its requests: that is for a handover to a new process. One started beside
  another by mistake does not fail with `Address already in use`; it logs a
  `warning` with the port.
- **If the core itself fails**, its isolate loses the connections it had, logs
  that, and serves on; at the fourth time within a minute the process ends
  with exit code 70. Run it under something that starts it again (above).

### What is inside

The library of `relic` is that of
[`relic_native`](https://pub.dev/packages/relic_native), part of Serverpod's
Relic, whose version `dartisan doctor` prints; that of `core` is Daravel's own,
written in Rust. The package,
`withNativeEngine()` and the settings are named after their role, so they stay
as they are should another library take its place; what differs from `dart:io`
(above) may change then, which the changelog says.

`daravel_native` is MIT-licensed, like the rest of Daravel; relic_native is
BSD-3-Clause. `daravel_native` is an independent Daravel package, not
affiliated with, sponsored by or endorsed by Serverpod AB or the Relic
authors. `dart build cli` adds relic_native's prebuilt library to the bundle,
and that library statically includes AWS-LC (Apache-2.0/ISC, with MIT and
MIT-0 parts), zlib (Zlib licence), zio and ztls (MIT), the Zig runtime (MIT,
with code from musl) and, on Windows, parts of mingw-w64; on Linux it also
holds a few objects of glibc's `libc_nonshared` (LGPL-2.1-or-later, with
glibc's exception for linking them into any program). An application
distributed to others (a Docker image, an installer, a customer's server)
ships the package's
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_native/THIRD_PARTY_NOTICES.md)
with it. Apache-2.0 does not go with GPL-2.0-only: an application under that
licence should not distribute the library.

## Topology

Run Daravel behind a reverse proxy (Caddy, nginx) that terminates TLS and
compresses responses, and trust that proxy explicitly, for the headers
it sets (nginx with the usual `proxy_set_header` lines: `for,proto`; see
[Behind a load balancer](#behind-a-load-balancer) for the others):

```bash
TRUSTED_PROXIES=10.0.0.0/8
TRUSTED_HEADERS=for,proto
```

Without it, `X-Forwarded-*` headers are ignored.

The proxy also keeps slow clients away from the application. Without one, on
`dart:io`, a client that never finishes its request head holds its connection
for 1 to 2 times `HTTP_IDLE_TIMEOUT` (60 seconds by default): lower it when
nothing stands in front. One that reads a large answer slowly keeps all of it in
memory ([Large answers and slow readers](responses.md#large-answers-and-slow-readers)).

A rule of the proxy that guards a path has to decode the path before it compares
it, for `/%61dmin` is `/admin`. nginx does so for a `location`; in HAProxy compare
`path,url_dec`, not `path`. Guard the route in the application too: a middleware
on it holds however the path was written.

On the [native engine](#native-http-engine-experimental) the proxy is not
optional: it has to frame request bodies again (nginx's default request
buffering, Caddy, HAProxy), and no client reaches the engine directly.

### Behind a load balancer

A load balancer or proxy connects to the application itself, so the
request's address, scheme and host are its own unless the application
trusts the headers it adds. `TRUSTED_PROXIES` names the peers to trust: a
comma-separated list of addresses and CIDR ranges (`10.0.0.0/16,192.168.1.10`),
or `*` for every peer. Then Daravel mounts `TrustProxiesMiddleware` first,
after metrics and before maintenance mode and your own middleware, as
Laravel's `trustProxies` middleware. Unset or empty, no peer is trusted. A
value that is not an address or a range stops the boot with a
`ConfigException`.

`TRUSTED_HEADERS` limits the headers taken from a trusted peer: `for`,
`proto`, `host` and `port` (`X-Forwarded-For`, `-Proto`, `-Host`, `-Port`),
or `aws-elb` for `for,proto,port`. Unset, all four are taken. In code,
`withMiddleware` does the same, as Laravel's
`$middleware->trustProxies(at:, headers:)`; what it sets wins over the
environment (`at: []` trusts none), and a `TrustProxiesMiddleware` you
mount yourself in the global stack is used instead, even one a service
provider mounts when it boots. A trusted peer's
request id (`REQUEST_ID_TRUST_HEADER`) is taken whatever
`TRUSTED_HEADERS` says:

```dart
.withMiddleware((middleware) {
  middleware.trustProxies(
    at: ['10.0.0.0/16'],
    headers: TrustProxiesMiddleware.awsElbHeaders,
  );
})
```

Trust only the headers your proxy sets or overwrites on every request.
One it passes through unchanged is the client's own, so a client could
choose `request.host`, `request.port` and `fullUrl`:

- **AWS ALB** appends to `X-Forwarded-For` and sets `X-Forwarded-Proto`
  and `-Port`, and keeps the client's `Host`; it passes the client's
  `X-Forwarded-Host` through. Trust the VPC subnets the load balancer runs
  in (`TRUSTED_PROXIES=10.0.0.0/16`) with `TRUSTED_HEADERS=aws-elb`
  (`for,proto,port`). Keep its X-Forwarded-For processing mode `append`
  (`routing.http.xff_header_processing.mode`, the default): `preserve`
  passes the client's header on unchanged, so the client chooses
  `request.ip`, and `remove` leaves the ALB's own address. Client port
  preservation (`routing.http.xff_client_port.enabled`) may be on: the
  hop is then `address:port`, and its port is taken off (below).
- **CloudFront in front of an ALB** reaches the application through the
  ALB, which appends CloudFront's address to `X-Forwarded-For` and sets
  `-Proto` and `-Port` for the connection from CloudFront: use
  `TRUSTED_HEADERS=aws-elb` here too. The scheme is the one from
  CloudFront to the ALB: with an origin protocol policy of HTTPS only it
  is always `https`, so make the viewer protocol policy redirect HTTP to
  HTTPS (or HTTPS only) as well; "Match viewer" gives the viewer's.
  Trust the ALB subnets as above.
  Trust CloudFront's published ranges as well only if `request.ip` must be
  the viewer's address rather than CloudFront's. Forward the `Host` header
  to the origin, or `request.host` is the ALB's name.
- **nginx** sets only the headers it is told to and passes the others
  through, so with the usual
  `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;` and
  `proxy_set_header X-Forwarded-Proto $scheme;` use
  `TRUSTED_HEADERS=for,proto` (with `proxy_set_header Host $host;` for the
  host). To trust all four, overwrite the other two as well:
  `proxy_set_header X-Forwarded-Host $host;` and
  `proxy_set_header X-Forwarded-Port $server_port;`.
- **Caddy** (`reverse_proxy`) sets `X-Forwarded-For`, `-Proto` and `-Host`,
  ignoring the client's, and passes `X-Forwarded-Port` through: use
  `TRUSTED_HEADERS=for,proto,host`.
- **One nginx or Caddy on the same machine**: `TRUSTED_PROXIES=127.0.0.1`,
  with the headers above.
- `*` trusts whichever peer connects, as Laravel does: only that peer
  counts as a proxy in `X-Forwarded-For`, so the client is the rightmost
  address there, the one the peer saw. Use it only when nothing but the
  proxy can reach the application, since any peer may set the scheme and
  host.
- Each hop of `X-Forwarded-For` is read as Laravel reads it:
  `203.0.113.7:50001` is `203.0.113.7` (a gateway such as Azure
  Application Gateway appends the client's port, which would otherwise
  give each connection its own `request.ip` and its own rate limit),
  `[2001:db8::7]:443` is `2001:db8::7`, and a hop that is not an address
  is dropped. Such a hop (`unknown`, `_hidden`) hides the hops on its
  left: the client is the rightmost untrusted address on its right
  (`unknown, 198.51.100.7` gives `198.51.100.7`), and only when there is
  none, the first trusted hop after it, or the peer.
  `request.ips` lists the hops read, without their ports.
- An IPv4 peer on a dual-stack socket (`::ffff:10.0.0.1`) matches IPv4
  ranges, and a range written `::ffff:10.0.0.0/104` (IPv4-mapped, /96 or
  longer) is an IPv4 range. Other IPv6 ranges (`::/0`, `::ffff:0:0/95`)
  hold no IPv4 address, mapped or not. Laravel also matches a
  mapped address against IPv6 ranges and never an IPv4 peer against a
  mapped range; Daravel reads a mapped address as the IPv4 host it is, so
  that `::/0` does not trust every IPv4 client of a dual-stack socket.

With the proxy trusted, `request.url` and `request.fullUrl` are the URL the
client asked for: scheme, host and port from the proxy, and `fullUrl` with
the query string in the order sent (Laravel sorts it by key; Daravel keeps
the order). Escapes of characters that need none are decoded, as Dart's
`Uri` reads the request (`%7e` is `~`).
`request.fullUrlWithQuery({'page': 2})` and `fullUrlWithoutQuery('page')`
change the query, encoded as PHP's `http_build_query` does.

Let that proxy buffer responses (nginx `proxy_buffering on`, its default):
it reads a large response at once, so a client that stops reading holds the
proxy's buffer, not one of the application's in-flight slots. Without such a
proxy, a client that stops reading holds its response and its slot until
[`HTTP_SEND_TIMEOUT`](configuration.md) disconnects it (300 seconds; with
`dart:io` on Linux alone).
[Server-sent events and WebSockets](responses.md#server-sent-events-and-websockets)
have limits of their own besides.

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
`.dockerignore` lets encrypted files into the image. A wrong key or a
damaged file, an empty one too, stops the boot with a clear error, and `dartisan doctor` warns when an encrypted file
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
listener or a background task) is logged instead of ending it. On `SIGTERM`
the current job or tick has `SHUTDOWN_TIMEOUT` to finish. Scheduled console
commands run when the server is started with `dartisan serve`; started as
`bin/server`, the embedded scheduler runs jobs, closures and `exec` tasks.
Embedding needs a database that is not in memory (`:memory:` is refused) and
a queue other than `memory`, whose jobs stay in the isolate that dispatched
them (`serve` refuses it, as it does with `APP_ISOLATES` above 1). For
several instances, keep one embedded scheduler (or run `schedule:work`
separately) and scale queue workers on their own.

By default the embedded queue worker is one worker: it runs one job at a time, from
the queues `SERVER_EMBED_QUEUES` lists (`high,default,emails`), first queue
first, or from `QUEUE_DEFAULT` alone when it is not set. On a queue that
holds jobs (`database`, `redis`), a job sent to a queue outside that list
(`.onQueue('reports')`) waits until some worker takes that queue: list
every queue the application dispatches to. With the database queue,
`dartisan doctor` notes every queue whose jobs have waited more than five
minutes and names the likely cause (`SERVER_EMBED_QUEUES=default,reports`
to set, a paused queue, another runtime's jobs, or a worker that is
behind); with `redis` nothing does. A note never fails `doctor
--production`: the deploy or restart it gates is what drains a backlog.

One worker means one long job (a video, a large export) holds back every
queue behind it. `SERVER_EMBED_QUEUE_WORKERS` runs several workers
instead, as Supervisor programs of `queue:work --queue=...` would: groups
separated by `;`, each the queues of its workers in the order they are
worked, and `*N` for N workers on them.

```bash
SERVER_EMBED_QUEUE=true
SERVER_EMBED_QUEUE_WORKERS="webhooks,messages;media*2"
```

This runs three queue isolates, `queue:1` on `webhooks` then `messages`,
and `queue:2` and `queue:3` on `media`: a long `media` job no longer delays
a webhook, and two `media` jobs run at once (the queue driver hands each
job to one worker). It replaces `SERVER_EMBED_QUEUES`, which it ignores
while it names a group, and runs only with `SERVER_EMBED_QUEUE=true` (the
server logs a warning otherwise). Each worker is an isolate of its own,
started again on its own like the one worker, and all of them stop within
the same `SHUTDOWN_TIMEOUT` when the server drains. They count in the
isolate budget the server sizes itself with: each takes a share of the cores
that `APP_ISOLATES=auto` and the default hashing concurrency leave to HTTP.
Each also opens a database pool of its own: N workers take N × `DB_POOL_SIZE`
of the database's `max_connections`, and `dartisan doctor` counts them in its
connection pool line.
A group without a queue, or a count outside 1 to 64, keeps `serve` from
starting with the variable named. `dartisan doctor` reads the groups too,
and suggests one more group for a queue whose jobs nobody takes.

For a worker count that follows the backlog, or per-queue balancing,
embed Horizon (`serve --embed-worker=horizon`) with supervisor plans that
name those queues and allow more than one worker in all (`maxProcesses`
caps a plan's worker count and defaults to 1, see [Horizon](horizon.md)),
or run worker processes of their own (`queue:work --queue=reports`).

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

This restart leaves a gap of a second or more in which the proxy answers `502`,
as long as the new release takes to boot. [Deploying without a
gap](#deploying-without-a-gap) replaces it, also for a server of one process
([behind nginx](#one-server-behind-nginx)).

When the database runs on this server too, connect to it over its
[Unix socket](database.md#a-database-on-the-same-machine): that takes less of
the processor than TCP. With `PrivateTmp=true`, as in the unit below, a socket in
`/tmp` is not seen.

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
warning fails the gate. Jobs waiting on the queue (`api-queue` stopped, or
behind) are a note there: the restart that follows still runs. A port
already in use is only a note too: on a redeploy the server being replaced
still holds it until the restart the gate lets through, so
`doctor --production` passes. Doctor cannot tell that server from another
program on the port. While anything else listens there, the new `serve` fails
at its bind (`Address already in use`), but only after the command above has
moved `current` (point it back at the previous release to roll back). That
holds for another Daravel server too: the isolates of one process share a
port, two processes cannot, so a new server does not start beside the old one
on the same port, except with `HTTP_NATIVE_BACKEND=core` on Linux
([Deploying without a gap](#deploying-without-a-gap) shows both ways that do
work). Any other bind error,
such as an `APP_HOST` this machine does not have or a port it may not bind,
stays a warning and fails the gate.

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

The server, `queue:work`, `schedule:work` and `horizon` have glibc give back the
memory of a large upload or download once it is free (since 1.36.0). By itself
glibc keeps such buffers, for each thread of its own, so the process stays about
as large as its files made it, on either engine. That is no leak, but a memory
limit (`MemoryMax`, a container's) is nearer. After six clients had each sent
and fetched eight files of 30 MB, a server of two isolates held 400 to 450 MB,
and 90 to 190 MB with this, for the same processor time (three runs each).
Uploads of 300 KB took about a tenth more of it, answers of that size the same.
`MEMORY_GIVE_BACK=false` leaves glibc as it is. So does each of
`MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`, `MALLOC_TRIM_THRESHOLD_` and
`GLIBC_TUNABLES` for what it sets: glibc reads them when the process starts, so
they belong in the unit, or in `environment:` of a container, not in `.env`. On
1.35.0 and before, `MALLOC_ARENA_MAX=4 MALLOC_MMAP_THRESHOLD_=131072
MALLOC_TRIM_THRESHOLD_=131072` there does the same. musl (Alpine) has no such
settings.

The workers are the same unit with another command; both stop cleanly on
`SIGTERM` after the current job:

```ini
# /etc/systemd/system/api-queue.service ([Unit]/[Install] as above)
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan queue:work --max-time=3600
Restart=always
RestartSec=2
TimeoutStopSec=90

# /etc/systemd/system/api-schedule.service
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan schedule:work
Restart=always
RestartSec=2
```

`--max-time` restarts the queue worker every hour, and `dartisan
queue:restart` asks running workers to exit after their current job (for
example at the end of a deploy). Set `TimeoutStopSec` above the longest job.

A worker also ends, with exit code 1, when a job ran past its `timeout` and
can run again. It does not wait before it ends: the wait between two starts
is the process manager's. Keep `RestartSec=2`: with systemd's default of
100 ms, a worker that ends five times within 10 seconds (jobs with a timeout
of a second, say) is not started again at all (`StartLimitBurst`). In a
container use `restart: unless-stopped` (Docker waits longer after each quick
end) or Kubernetes' `restartPolicy: Always`; `on-failure` does not start a
worker again that ended for `--max-time`, which is exit code 0. A worker
started while the queue's store is down does not end: it asks again, with a
growing wait.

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
through Caddy, and trust it for the headers it sets with
`TRUSTED_PROXIES=127.0.0.1` and `TRUSTED_HEADERS=for,proto,host`. To move
a Laravel application over endpoint by endpoint behind the same Caddy, see
[Migrating from Laravel](migrating-from-laravel.md).

### Deploying without a gap

`systemctl restart` stops the old server and then starts the new one. In
between nothing listens on the port, and the proxy answers `502`: 0.9 seconds
in our measurement, which cost 1,800 of 60,000 requests at 2,000 a second. To
lose none, run two processes behind the proxy and let `SIGHUP`
[swap them](#swapping-to-a-new-release). The new processes start on two other
ports, and the old ones stop only when those are ready.

Change these lines in `api.service`:

```ini
Environment=APP_PROCESSES=2 APP_ISOLATES=2 SHUTDOWN_DRAIN_DELAY=2s SHUTDOWN_TIMEOUT=25s
ExecReload=/srv/api/current/bin/server serve:swap
KillMode=mixed
```

`KillMode=mixed` sends the `SIGTERM` of a stop to the supervisor alone, which
stops its processes itself; by default systemd sends it to each of them too.

Each process has its own pools and its own `process` cache store, so
`CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE` have to name a
shared store, or the server does not start.

The proxy lists both pairs of ports and sends requests only to a process whose
`/up/ready` answers `200`. In HAProxy:

```
backend api
    option httpchk
    http-check send meth GET uri /up/ready ver HTTP/1.1 hdr Host api.example.com
    default-server check inter 500ms fall 1 rise 1
    retries 3
    option redispatch
    server p0 127.0.0.1:8000
    server p1 127.0.0.1:8001
    server p2 127.0.0.1:8002
    server p3 127.0.0.1:8003
```

The first start with these settings is still a restart. From then on the last
line of the deploy reloads the server:

```bash
sudo systemctl reload api && sudo systemctl restart api-queue api-schedule
```

`reload` returns when the swap is over, and fails when it was rolled back: the
log says why, and the old release serves on
([Waiting for the outcome](#waiting-for-the-outcome)). With this
HAProxy configuration a swap at 2,000 requests a second lost none of 60,000, on
`dart:io` and on the native engine. The same with Caddy is under
[Swapping to a new release](#swapping-to-a-new-release); it was not measured.

#### One server behind nginx

One process with its isolates needs no second one to be swapped, and no shared
store: `SERVER_SWAP=true`
([One process that can swap](#one-process-that-can-swap)) starts the next
release beside it, on `APP_PORT + 1`. Change these lines of `api.service`:

```ini
[Service]
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/server
ExecReload=/srv/api/current/bin/server serve:swap
KillMode=mixed
Environment=SERVER_SWAP=true APP_ISOLATES=4 SHUTDOWN_DRAIN_DELAY=2s SHUTDOWN_TIMEOUT=25s
```

`KillMode=mixed` sends the `SIGTERM` of a stop to the supervisor alone, which
stops the server itself. `bin/server.dart` has to hand its arguments on
(`arguments: args`, [above](#waiting-for-the-outcome)), or `ExecReload` would
start a second server.

`systemctl reload` runs `ExecReload` as the user of the unit, waits for it and
fails when it does. systemd gives it `TimeoutStartSec` (90 seconds by default):
keep that above `SERVER_READY_TIMEOUT` and `SHUTDOWN_TIMEOUT` together, and 12
seconds more.

nginx lists both ports. `max_fails=0` keeps it from setting the idle one aside
for ten seconds, in which the next release may already be the only one there:

```nginx
upstream api {
    server 127.0.0.1:8000 max_fails=0;
    server 127.0.0.1:8001 max_fails=0;
    keepalive 64;
}

server {
    server_name api.example.com;
    # listen, ssl_certificate, ...

    # WebSockets: the path of yours, /app/ with Reverb.
    location /app/ {
        proxy_pass http://api;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 1h;
    }

    location / {
        proxy_pass http://api;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

A connection to the idle port is refused at once, and nginx tries the other one,
also for a `POST`, since nothing was sent yet. It writes a line to its error log
each time (`connect() failed (111: Connection refused)`). A `PUT` or `DELETE`
that was sent and is cut off in the drain may be sent again, to the other
release: nginx takes both for repeatable, `POST` and `PATCH` not.

Both changes take one restart: `sudo systemctl daemon-reload && sudo systemctl
restart api`, then `sudo nginx -t && sudo systemctl reload nginx`. From then on
this script on the server deploys the release that `rsync` brought, named by its
directory:

```bash
#!/usr/bin/env bash
# /srv/api/deploy.sh 20261229101500
set -euo pipefail
cd "/srv/api/releases/$1"
before=$(readlink -f /srv/api/current)

# The programs that the supervisor runs: two during a swap, then one.
running() {
  ps -o args= --ppid "$(systemctl show --value -p MainPID api)" 2> /dev/null |
    grep -x '/srv/api/releases/[^/]*/bin/server' | sort -u || true
}

ln -sfn /srv/api/shared/.env .env
ln -sfn /srv/api/shared/storage storage
./bin/dartisan migrate

ln -sfn "$PWD" /srv/api/current
if ! sudo systemctl reload api; then
  # Mostly the release before serves on, but the new one may have taken over
  # without the answer: a restart must find the one that serves.
  for _ in $(seq 60); do
    serving=$(running)
    [[ $serving == *$'\n'* ]] || break
    sleep 1
  done
  [[ $serving == /* && $serving != *$'\n'* ]] || serving=$before/bin/server
  ln -sfn "${serving%/bin/server}" /srv/api/current
  sudo journalctl -u api -n 30 --no-pager
  exit 1
fi
sudo systemctl restart api-queue api-schedule
```

`./bin/dartisan` is in a bundle built `--with-cli`; without it, migrate as you do
now, before `current` moves. Leave out the last line where the queue and the
scheduler are embedded in the server.

**The way back** is the same script with the name of the release before: it
swaps to that one, and nothing is built. Migrations are not undone. A release
built with Daravel 1.35 or older takes a restart instead
([Upgrading](upgrading.md#back-to-135)).

What does not go with a swap:

- **A migration the release before cannot live with.** It serves while
  `migrate` runs, until the new one is ready, and on after a rollback. Add
  columns in one release and drop what nobody reads any more in a later one.
- **`APP_PORT`, `APP_ISOLATES` and the other settings that place and size the
  server** ([above](#swapping-to-a-new-release)), and any change of the unit
  file: they take `daemon-reload` and a restart. So does a new version of the
  supervisor: it stays the one of the release the unit was started with, until
  the next restart.
- **`.env`** is one file for all releases here. The new processes read it as it
  is then, and so does the release before when it comes back or when one of its
  processes is started again: keep a value until no release needs it.
- **A SQLite database in the directory of the release.** The next release has
  another directory and would start with another file. Keep it in `storage/`, or
  name it by an absolute path.
- **What lives in the process**: open WebSockets are closed and connect again,
  and a `process` cache store starts empty.
- **A second application on the next port.** This one takes `APP_PORT` and
  `APP_PORT + 1`: give the other one 8010, say.

nginx without active health checks does not ask `/up/ready`. A release that does
not start gets no request, but one that listens and does not get ready (its
database is not reachable, say) takes about half of them until it is rolled
back, after `SERVER_READY_TIMEOUT`. HAProxy and Caddy, which check it, send it
none. The swap behind nginx was not measured.

#### Two processes on one port

With `DARAVEL_ENGINE=native` and its `core` on Linux, a new process of the
same user can listen on the port while the old one still serves: start it,
wait until it listens, then send `SIGTERM` to the old one. In 12 such handovers under 1,900
requests a second, none of about 205,000 requests was lost. A process of your
own that listens by mistake is let in the same way, and the log warns of it. It
was tried on Linux only.

## Backups

`dartisan db:backup` copies a SQLite database while the server keeps
running. It uses SQLite's `VACUUM INTO`, which writes a consistent,
compacted copy even while other connections write (copying the file with
`cp` can catch a write half done), checks the copy with
`PRAGMA integrity_check`, and never overwrites a file:

```bash
dart run bin/dartisan.dart db:backup                  # storage/backups/database-<time>.sqlite
dart run bin/dartisan.dart db:backup --keep=14        # and delete all but the newest 14 of this database
dart run bin/dartisan.dart db:backup --output=/mnt/backups/app.sqlite
```

`--keep` counts the files named as the new backup is, whatever the date and the time in
the name (`2027-01-02-020000`, `20270102T0200`, `02-01-2027`); any other number is a part
of the name. So the backups of other databases in that directory stay.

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
`redirect` and `template` are not applied. These answers are not logged as
errors; a reporter of yours (`withExceptions`) hears of them.

The queue workers and the scheduler stop as well, as Laravel's do (since
1.38.0; before, only requests did):

- A worker (`queue:work`, the embedded one, Horizon's) takes no new job. It
  does not end: it waits, looks again every `--sleep` and goes on after `up`.
  It does not notice `down` at once: see below. With `--stop-when-empty` or
  `--once`, `queue:work` ends without a job. `queue:work --force`, and a
  Horizon supervisor with `force: true`, work all the same. The embedded
  worker has no such setting: an application that needs its jobs done while
  it is down runs `queue:work --force` beside it.
- A scheduled task that is due is skipped (`ScheduledTaskSkipped` with reason
  `maintenance`), and is not made up for after `up`. A task with
  `evenInMaintenanceMode()` runs. One that is to end the maintenance itself
  (`schedule.command('up')`) needs it.

**`down` does not wait for running jobs, and it is no lock.** A job or a task
that has begun goes on to its end. Workers take no new ones once they have
read that the application is down: a second or two later, as long as the
queue and the maintenance store answer. While that store does not
([Several servers](#several-servers)), what a worker knew last holds, and one
that knew the application as up goes on taking jobs.

What must not meet a running job, a migration that changes a table in use,
say, needs the workers stopped. No list of busy workers or reserved jobs
replaces that: it may be some seconds old, and a job may begin after it.

1. `dartisan down`.
2. Stop the workers and the scheduler: their services with the process
   manager, Horizon also with `dartisan horizon:terminate --wait`, embedded
   ones with their server. Each waits for its running jobs, up to a time
   limit (`TimeoutStopSec`, `HORIZON_SHUTDOWN_TIMEOUT`, `SHUTDOWN_TIMEOUT`),
   and cuts off what takes longer: set it above your longest job. One that
   the process manager starts again meanwhile waits: it reads that the
   application is down, and takes it for down when it cannot read that.
3. Migrate, start them again, and `dartisan up`.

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
queue workers and the scheduler of an isolate read it together, before a job
or a task, once a second at most too, and hold on to the state read last in
the same way when they cannot. The store must be one the servers share (`redis`, `database`, a `file` store
on shared storage): `down` and `up` refuse a store of one isolate or
one process (`memory`, `process`), which lives in the command's own process, and a boot outside
`APP_ENV=testing` logs a warning for them. An unknown store name fails the
boot.

If the store cannot be read, or does not answer within five seconds, a
server keeps the state it read last: a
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
`laravel-cache-` for an `APP_NAME` of Laravel), and
`REDIS_SERIALIZER=php` so both read the payload
([Redis](redis.md#with-laravel-on-the-same-redis)).

On a `database` store that shares the `cache` table and the
`CACHE_PREFIX` with Laravel, and with `APP_MAINTENANCE_DRIVER=cache` on
both sides, only one direction works. Daravel reads what
`php artisan down` wrote: it is down with the same options, until `up`
on either side. The secret is one for both, the bypass cookie each
application's own. The paths that Laravel's middleware excepts from
maintenance mode (`api/*`, say) are part of what it wrote, so they stay
open in Daravel too.

Laravel cannot read what `dartisan down` writes there. Until
`dartisan up`, whatever asks Laravel whether it is down fails: its
requests, its queue workers and scheduled tasks, `php artisan down` and
`php artisan up`. So take both down with `php artisan down`, or keep
them apart: another store in `APP_MAINTENANCE_STORE`, or a different
`CACHE_PREFIX` for each. With a prefix alone, a `cache:clear` on either
side still empties the whole table and ends the maintenance of both.

An entry that is there and cannot be read, a damaged one, means down
without options: nobody gets past it, only the health routes answer, and
each server isolate logs one warning. `dartisan up` removes it.

## Production checklist

- `APP_ENV=production`, `APP_DEBUG=false` (boot fails otherwise unless
  explicitly allowed), a 32-byte `APP_KEY` from a secret manager (the
  server does not start in production without one; `migrate` and the other
  commands that do not serve still run).
- With an `https` `APP_URL`, no `SESSION_SECURE_COOKIE=false`: with it a
  production boot logs a warning and `doctor --production` fails. Unset,
  the session cookie is Secure.
- `dart run bin/dartisan.dart doctor --production` checks configuration,
  database reachability, public `/metrics`, `QUEUE_CONNECTION=sync` and
  more; run it in the container entrypoint.
- Health endpoints: `/up` (liveness) and `/up/ready` (readiness). Each
  worker runs the readiness checks once at a time and answers the probes of
  the next second from that result, so frequent probes cost one run per
  second, not one per probe. A check that passes its 2 s timeout fails,
  but goes on (a `SELECT 1` holds its pool connection until the database's
  own timeout), and is not started again until it ends, or for at most 30
  timeouts and at least a minute (`HealthChecker.abandonAfter`): a
  database that stops answering holds one connection of each worker, not
  one more per probe, and a check that never ends is started again then
  instead of failing readiness until the server restarts. Without `APP_DEBUG` the `/up/ready` body leaves
  out what a failing check said (a host, a connection string): it goes to
  the log.
- A failing check answers `503`, unless it is not critical: then, once it
  has passed in one of the server's isolates, the answer stays `200` with
  `"status": "degraded"` and the check marked `"critical": false`. Use that
  for a service every instance shares and requests can do without: a `503`
  from all of them at once helps nobody. The checks of a cache in Redis and
  of Redis itself work so ([Redis](redis.md#configuration)); one of your own
  is critical unless it says otherwise:
  `CallbackHealthCheck('search', ping, critical: false)` in
  `withHealthChecks`, or a class that implements `LeveledHealthCheck`. Alert
  on the metric `health_check_up`, which has both kinds.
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
