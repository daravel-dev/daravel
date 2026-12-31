# Benchmarks

Daravel publishes a number only with the script that produced it, the
machine it ran on and the raw measurements. This page
compares Daravel with Laravel 12, and with Laravel's frameworks for Go and
for Rust, doing the same work. The harness and the internal targets are in
[Performance](performance.md).

## What is compared

Each server answers the same seven endpoints, on the same database and the
same cores:

- **Daravel**: the AOT build on each of its two HTTP engines: `dart:io`,
  the default, and [native](deployment.md#native-http-engine-experimental)
  (`DARAVEL_ENGINE=native`). A worker is an isolate.
- **An earlier Daravel**, when the run names one: the AOT build of its tag,
  so that two versions are compared on one machine, in one run.
- **Laravel Octane**: Laravel 12 on PHP 8.4 with OPcache, on FrankenPHP's
  worker mode (the application stays in memory between requests).
- **Laravel classic**: the same Laravel on FrankenPHP without worker mode,
  which boots the application for every request, as php-fpm does. It has
  no worker setting and uses every core the servers have.
- **Laravel Go** and **Laravel Rust**: Laravel's own frameworks for those
  languages, both betas when this was written, at the versions pinned in
  `bench/laravel-go/` and `bench/laravel-rust/`. A worker is a thread that
  runs Go code (`GOMAXPROCS`) or a Tokio worker thread
  (`TOKIO_WORKER_THREADS`): neither framework has a setting of its own for
  it.

Each is measured with one worker, and with as many as the run is given (four
unless it says otherwise).

| Scenario | Endpoint | Work |
| :-- | :-- | :-- |
| framework overhead | `GET /ping` | a text response, no database |
| JSON + one query | `GET /api/users/42` | `findOrFail`, the model as JSON |
| validation + insert | `POST /api/users` | two rules, an insert in a transaction |
| eager loading | `GET /api/posts` | 20 posts with their author and 10 comments each |
| rate limited route | `GET /api/throttled` | `throttle` with a limit never reached |
| token + rate limit + cache | `GET /api/session` | a bearer token of Sanctum's table, `throttle`, a cached read |
| login | `POST /api/login` | find a user, verify a bcrypt hash (cost 10) |

The Laravel endpoints in `bench/laravel/overlay/` mirror
`bench/lib/bench_app.dart`: the same routes, validation rules, queries and
responses. Laravel's configuration, routes and events are cached, as in
production. Daravel seeds the database (1 000 users, 200 posts, 2 000
comments) and Laravel verifies its `$2y$` hashes as they are.

The Go and the Rust application hold the same endpoints, written with each
framework's own router, models, validation, rate limiter, hashing and
cache, and read the same database. Neither framework has a package like
Sanctum, so their token check is application code on the framework's guard
interface, doing Sanctum's steps.

## How a published run is made

`bench/public.sh` runs everything on one Linux machine with Docker, and
writes the results into `bench/results/<date>-<host>/`:

1. **The environment**: CPU model, cores and threads per core, memory,
   virtualisation, CPU governor, kernel, Docker, the digest of the Dart
   image, PHP, FrankenPHP, Laravel, Octane, Laravel Go, Laravel Rust,
   PostgreSQL, oha, the commit, and the load and containers on the machine
   before the run. A copy published in this repository is named by its
   date only and keeps the software, the settings and the CPUs of each
   side; it names the CPU by family, cores and threads, says whether the
   machine is virtualised, and leaves out the memory, the governor, the
   kernel, the Docker version and the load and containers before the run.
2. **Several runs** of every scenario, five of 10 seconds each unless the
   settings say otherwise, after a 2-second warm-up, at 64 keep-alive
   connections. Each run begins with another server, so that none is always
   the first on a cool machine. A table gives the median, with the
   lowest and highest run beside it, so one noisy run shows as spread
   instead of moving the number. A second table gives the cores each
   server kept busy: its CPU time over the time of the load.
3. **Noise**: one server is measured again at the beginning and at the end
   of each run. The report says how far it differs from itself, and a
   difference between two servers that is no larger says nothing.
4. **PostgreSQL**: the scenarios that query (2 to 4, and the overloads of
   scenarios 11 and 12), as many runs again, against a fresh PostgreSQL 17
   server.
5. **Overload**: Daravel alone (Laravel has no equivalent) flooded with
   512 connections on scenario 2's endpoint, without a limit, with none set
   (what a server does by itself in production; the runs below were made
   before this one was added), with `HTTP_MAX_IN_FLIGHT` and with
   `HTTP_MAX_QUEUE_DELAY` added
   ([load shedding](deployment.md#load-shedding)): goodput, p99 of the
   successful requests and the share refused with `503`, in every run. Twice:
   with clients that retry at once (closed loop, scenario 11), and at a
   fixed arrival rate 1.5 times the capacity from clients that do not
   (open loop, scenario 12), the load that shedding is meant for.
6. **A saturation curve**: `/ping` and the JSON scenario at 16, 64, 256 and
   1 024 connections, with plain `dart:io` beside them for `/ping`.
7. **A second load generator**: [oha](https://github.com/hatoo/oha),
   written in Rust (pinned version, checksum verified), measures Daravel,
   Octane, Laravel Go and Laravel Rust on the GET scenarios. If its numbers and the harness's agree,
   the results do not come from the Dart load generator.
8. **The raw data**: the JSON of every run stays next to `report.md` and
   `summary.json`.

The servers (and PostgreSQL) get as many physical cores as the larger
worker count, one thread of each, and the load generators every thread of
the other cores, so they never compete for a core, and four workers have
four cores whatever a server runs outside its workers.

The load generator writes prepared requests to bare sockets and reads no more
of an answer than its status and its end. Where it had no core left while the
server still had, the number has a `≥` before it: the server can do that, and
perhaps more.

### Differences that remain

- Laravel's rate limiter uses the `array` cache, so each Octane worker
  counts on its own; Daravel's limit is shared by every isolate through
  the coordinator, which costs a message per request.
- `/ping` is registered outside Laravel's `web` middleware group (no
  session, no CSRF), as Daravel's `/ping` has none.
- On PostgreSQL, Daravel keeps a pool of 4 connections per isolate, while
  PHP holds one connection per Octane worker, and classic connects for
  every request. Laravel Go and Laravel Rust keep their default pool, 10
  connections for the process. Each is the runtime's normal setup.
- With one worker a server may still use more than one core. Daravel
  hashes passwords on isolates outside its request isolates, Laravel Rust
  on Tokio's blocking pool, Laravel Rust's SQLite driver runs every
  pooled connection on a thread of its own, and FrankenPHP has threads
  besides its worker. The table of cores says how many each server used.
- Sanctum saves the token's `last_used_at` on every request, which reaches
  the database when the second differs from the one in the row it read; the
  Go and the Rust application follow the same rule, and Daravel writes it
  when the row has no time yet or its time is a minute or more old.
  Requests that read the row at the same moment each write it: with 64
  connections on the benchmark's one token, on PostgreSQL, Laravel wrote it
  one to five times a second and the Go and the Rust application 30 to 60
  times a second.
- Scenarios 5 and 14 count every request against one rate limit key (one
  address, one user).
- SQLite is a file on the same disk for every server: Daravel's and
  Laravel's drivers both use WAL, `busy_timeout` 5000 and
  `synchronous=NORMAL`, and the Go and the Rust application are set the
  same.

The first two favour Laravel.

## Results

### Published runs

**2026-12-31, on GitHub's Arm runner**: [report](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31-github/report.md)
and raw data in
[`bench/results/2026-12-31-github/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31-github),
measured by a workflow that everybody can read and repeat
([run](https://github.com/daravel-dev/daravel/actions/runs/52888190773)).
Daravel 1.36.2 on both engines, beside Daravel 1.27.15, and Laravel Go and
Laravel Rust 0.2.0, both betas. A virtual machine with four Neoverse-V3 cores:
the servers on one of them, the load generators on the other three. Five runs
of 5 seconds per scenario.

One worker, 64 connections, requests per second, median of the five runs:

| Scenario | Daravel, native | Daravel, `dart:io` | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| `GET /ping` | 146 500 | 40 802 | 27 310 | 2 236 | 812 | 41 558 | 100 466 |
| JSON + one query | 53 053 | 24 816 | 17 296 | 1 522 | 454 | 17 133 | 47 708 |
| validation + insert | 16 092 | 11 546 | 9 580 | 992 | 368 | 6 951 | 13 056 |
| eager loading (20 posts) | 2 994 | 2 894 | 1 608 | 292 | 197 | 1 650 | 1 764 |
| rate limited route | 98 652 | 33 479 | 24 513 | 1 712 | 701 | 33 106 | 70 931 |
| token + rate limit + cache | 24 783 | 15 044 | – | 936 | 360 | 10 371 | 26 808 |
| login (bcrypt) | 18 | 18 | 18 | 18 | 18 | 17 | 19 |
| PostgreSQL: JSON + one query | 26 738 | 10 046 | 6 051 | 1 097 | 199 | 14 287 | 26 781 |
| PostgreSQL: validation + insert | 6 499 | 5 004 | 2 751 | 707 | 178 | 4 408 | 5 502 |
| PostgreSQL: eager loading | 2 499 | 1 740 | 648 | 255 | 114 | 1 738 | 1 221 |

What the run shows:

- On `dart:io`, the default engine, Daravel served 6.8 to 19.6 times
  Octane's throughput, except for login, which hashing bounds.
- Beside 1.27.15 on the same engine, 1.36.2 served 1.2 to 1.8 times as much
  on SQLite, login aside, and 1.7 to 2.7 times as much on PostgreSQL.
- The native engine, still experimental, served 1.4 to 3.5 times Laravel Go,
  login aside. Of the nine scenarios without login it was 11% to 105% ahead of
  Laravel Rust in seven and level with it on PostgreSQL's JSON + one query;
  Laravel Rust was 8% faster on token + rate limit + cache.
- Daravel on `dart:io` was 14% to 75% faster than Laravel Go in five of those
  nine and level with it in three; Laravel Go was 42% faster on PostgreSQL's
  JSON + one query. Laravel Rust was faster than Daravel on `dart:io` in seven.
- With 1.5 times as many requests as it can serve on PostgreSQL (scenario 12),
  `HTTP_MAX_IN_FLIGHT` kept the p99 of the successful requests at 5.6 ms on the
  native engine and 9.0 ms on `dart:io`; without a limit it was 2.4 and 3.3
  seconds, with errors. It refused 47% and 35% for that: 21 007 requests per
  second succeeded instead of 36 379 on the native engine, and 9 724 instead of
  10 936 on `dart:io`.
- The same server measured at the beginning and at the end of each run differed
  by up to 3%. In 15 comparisons oha gave 4% less to 2% more than the table.

**2026-12-31, on a laptop**: [report](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31/report.md)
and raw data in
[`bench/results/2026-12-31/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31).
The same versions with two workers. A laptop with an Intel Core i7 (8 cores /
16 threads), Linux in WSL2, no other containers running; the servers on two
cores, the load generators on the other six. Five runs of 6 seconds per
scenario. The numbers are this machine's: read the ratios.

Two workers, 64 connections, requests per second, median of the five runs:

| Scenario | Daravel, native | Daravel, `dart:io` | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| `GET /ping` | 29 886 | 13 895 | 8 931 | 1 268 | 582 | 14 925 | 23 687 |
| JSON + one query | 17 799 | 9 253 | 6 626 | 994 | 388 | 7 138 | 12 107 |
| validation + insert | 4 624 | 3 068 | 2 611 | 716 | 295 | 2 653 | 2 636 |
| eager loading (20 posts) | 2 395 | 2 045 | 1 134 | 225 | 162 | 1 226 | 1 496 |
| rate limited route | 24 710 | 13 924 | 9 885 | 1 016 | 516 | 12 341 | 17 393 |
| token + rate limit + cache | 9 828 | 6 462 | – | 664 | 308 | 4 729 | 7 732 |
| login (bcrypt) | 36 | 36 | 36 | 35 | 34 | 32 | 31 |
| PostgreSQL: JSON + one query | 9 707 | 5 047 | 3 228 | 593 | 163 | 5 734 | 7 394 |
| PostgreSQL: validation + insert | 2 268 | 2 115 | 1 194 | 336 | 141 | 1 943 | 2 294 |
| PostgreSQL: eager loading | 1 374 | 1 052 | 449 | 155 | 94 | 957 | 1 481 |

What the run shows:

- On `dart:io`, the default engine, Daravel served 4.3 to 13.7 times
  Octane's throughput, except for login, which hashing bounds.
- Beside 1.27.15 on the same engine, 1.36.2 served 1.2 to 1.8 times as much
  on SQLite, login aside, and 1.6 to 2.3 times as much on PostgreSQL.
- The native engine, still experimental, served 1.7 to 2.5 times Laravel Go
  and 1.3 to 1.8 times Laravel Rust on SQLite, login aside. On PostgreSQL it
  was 1.2 to 1.7 times Laravel Go, ahead of Laravel Rust on JSON + one query
  and level with it on the other two, with a longer p99 on eager loading
  (74 ms against 51).
- Daravel on `dart:io` was 9% to 67% faster than Laravel Go in eight of the
  ten scenarios and level with it on `GET /ping`; Laravel Go was 14% faster
  on PostgreSQL's JSON + one query. Laravel Rust was faster than Daravel on
  `dart:io` in seven of the ten.
- With one worker on PostgreSQL, validation + insert was Daravel's weak
  spot: 1 329 requests a second on the native engine and 1 303 on `dart:io`,
  against 1 834 for Laravel Go and 2 320 for Laravel Rust.
- On SQLite, which has one writer at a time, two workers inserted less than
  one: 4 624 against 6 476 on the native engine.
- Load shedding on PostgreSQL, one worker, 1.5 times the capacity from
  clients that do not retry (scenario 12): with both limits 73% were
  refused on the native engine and 47% on `dart:io`, no other request
  failed, and the p99 of the successful ones was 22 and 16 ms; without a
  limit it was over 4 s, with errors. Refusing costs throughput, and on the native
  engine more than it has to: 4 162 requests a second succeeded, against
  8 906 without a limit. There, requests that come together count as in
  flight next to each other, also those that would end one after another.
  On SQLite with two workers on `dart:io`, the p99 was still 2.7 s, with
  errors: the load generator's 512 connections all waited, each within the
  50 ms that the limit allows, and what was due waited for one of them.
  Clients that retry at once (scenario 11) leave little: with one worker on
  PostgreSQL, 157 successful requests a second on the native engine and 118
  on `dart:io`, against 8 797 and 3 714 without a limit.
- The same server measured at the beginning and at the end of each run
  differed by up to 8.3%, so a smaller difference says nothing. In 15
  comparisons oha gave 4% to 18% more than the table, the most for
  `GET /ping` on the native engine.

**2026-12-07**: [report](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-07/report.md)
and raw data in
[`bench/results/2026-12-07/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-07).
Daravel 1.27.15 with four workers on an AMD EPYC (24 cores / 48 threads, bare
metal). Do not compare its numbers with those above: it is another machine,
and the load generator of that time was slower and could hold a fast server
back. In that run, Daravel's `GET /ping` gave 47 914 requests a second,
Octane's 5 244, Laravel Go's 72 078 and Laravel Rust's 174 270.

### Laravel's Chirper benchmark

Laravel's post
[Laravel Rust: 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark)
measures one small JSON API, "Chirper", with MySQL and k6. `bench/chirper/` is
that API written with Daravel, and `bench/chirper-run/` runs the post's script
against it and against Laravel's own three applications, each on one core
behind the same proxy:
[report](https://github.com/daravel-dev/daravel/blob/main/bench/results/2026-12-31-chirper/report.md)
and raw data in
[`bench/results/2026-12-31-chirper/`](https://github.com/daravel-dev/daravel/tree/main/bench/results/2026-12-31-chirper),
[measured](https://github.com/daravel-dev/daravel/actions/runs/52888195245) on
three of GitHub's Arm runners, median of the three.

The script raises the load to 2 000 requests a second over 20 minutes. What
counts is the best 10 seconds without a failed request:

| Application | Requests per second | p50 | p99 | Its core was busy | Memory |
| :-- | --: | --: | --: | --: | --: |
| Daravel 1.36.2, native | 1 992 | 1 ms | 10 ms | 21% | 30 MiB |
| Daravel 1.36.2, `dart:io` | 1 991 | 1 ms | 11 ms | 28% | 51 MiB |
| Laravel Rust | 1 991 | 1 ms | 15 ms | 38% | 11 MiB |
| Laravel Go | 1 991 | 1 ms | 14 ms | 59% | 11 MiB |
| Laravel PHP (Octane) | 188 | 760 ms | 1 512 ms | 100% | 228 MiB |

All but PHP reached the end of the script, which is why their throughput is the
same: how busy the core was tells them apart. One of the three machines had an
older processor. There Laravel Go and Laravel Rust came to the end of their
core: their best such window held 1 703 and 1 808 requests a second, that of
Daravel 1 983 on `dart:io` and 1 993 on the native engine. Laravel's
applications are those of the post, on Laravel Go 0.1.1, Laravel Rust 0.1.0 and
Laravel 13.42. In the older run of 2026-12-13, on another machine, Daravel
1.28.2 held 259 requests a second.

For WebSocket connections (10 000 Laravel Echo clients on one server), see
[Broadcasting](broadcasting.md#capacity).

## Reading the numbers

- **Throughput and p99 together.** Requests per second say how much a
  server can do; p99 says what the slowest one in a hundred users waits.
  Under a fixed number of connections, latency is mostly time in the
  queue, so a faster server also has a lower p99.
- **The saturation curve.** While connections grow, throughput first rises
  and then stays flat while p99 keeps climbing: from there on, more
  clients only wait longer. Errors in the curve are responses of 400 or
  more and failed connections.
- **Per core.** Every server gets the same cores. Four workers on four
  cores is the fair comparison; one worker shows the cost of a single
  request path, where the cores table says no more than one was used.
- **Your own hardware.** The script needs Linux, Docker and more physical
  cores than workers (five or more by default). Run it before relying on any number here.

## Run it yourself

```bash
git clone https://github.com/daravel-dev/daravel && cd daravel
bash bench/public.sh                                  # well over an hour
RUNS=1 DURATION=3 CURVE=16,64 bash bench/public.sh    # a quick dry run
cat bench/results/*/report.md
```

`bench/laravel/compare.sh` runs a single comparison (`DB=pgsql` for
PostgreSQL, `CONNECTIONS=16,64,256` for several connection counts,
`CONTENDERS=` without Laravel Go and Laravel Rust). The
settings of both are in
[bench/README.md](https://github.com/daravel-dev/daravel/blob/main/bench/README.md).
