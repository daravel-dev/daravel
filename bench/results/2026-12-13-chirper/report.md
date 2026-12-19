# Laravel's Chirper benchmark: Daravel 1.28.2 beside Laravel PHP, Go and Rust (2026-12-13)

Laravel's post
[Laravel Rust: 18× the throughput of Laravel PHP](https://laravel.com/blog/laravel-rust-benchmark)
(1 December 2026, edited 3 December to add Laravel Go) measures one small
JSON API, "Chirper", in seven frameworks on Laravel Cloud. This is its
method, reproduced on one machine for Daravel's latest release and three
of the post's apps, Laravel PHP, Laravel Go and Laravel Rust, built from
Laravel's repository at the commit the post used
(`laravel/laravel-framework-benchmarking-2026@820bd6cd`). How to run it is
in [bench/README.md](../../README.md#laravels-chirper-benchmark); the
versions, image digests and container limits are in
[environment.txt](environment.txt).

## What was measured

- **The app.** `GET /api/v1/chirps` (50 chirps a page, newest first, each
  with its author, in Laravel's length-aware paginator JSON) and
  `GET /api/v1/chirps/{id}` (one chirp with its author), on MySQL 8.4 with
  the post's 10 authors and 200 chirps. Daravel's is `bench/chirper`,
  written with the packages published on pub.dev (daravel, daravel_mysql
  and dartisan_cli 1.28.2, pinned by `pubspec.lock`) and built AOT. The
  three Laravel apps are the post's, at that commit, built with the build
  commands of its README.
- **Settings.** Those of the post's README: Laravel PHP is Laravel 13.42 on
  PHP 8.5 with Octane 2.24 on FrankenPHP and `OCTANE_WORKERS=4`; Laravel Go
  (go.laravel.com 0.1.1) has `DB_MAX_CONNECTIONS=40`; Laravel Rust
  (laravel-rust 0.1.0) has `DB_MAX_CONNECTIONS=20`; all in production mode
  without debug. Daravel has its defaults for one core: one HTTP isolate
  (`APP_ISOLATES` is 1 when not set, whatever the number of cores) and the
  default pool of 10 MySQL connections for that isolate (`DB_POOL_SIZE`),
  with the environment of the `Dockerfile` that `dartisan new` writes
  (`APP_ENV=production`, `APP_DEBUG=false`, JSON logs) and
  `LOG_LEVEL=warning` as the others have it. Load shedding is off, its
  default: a new project's `.env.example` sets
  `HTTP_MAX_QUEUE_DELAY=200ms`, but its Docker image carries no `.env`.
- **Load.** The post's `k6/benchmark.js`, unmodified (its SHA-256 is checked
  before every build), run by k6 v2.3.0 with the flags of the post's
  `k6/run.sh`: `ramp` offers 1 to 2 000 requests per second, rising
  linearly over 20 minutes, and `steady` 50 per second for 5 minutes, both
  with a 5-second timeout and 200 preallocated / 1 500 maximum VUs; 50 % of
  the requests read the latest page, 20 % the next page, 10 % the previous
  page and 20 % one chirp. Before the load, k6 checks that responses are
  gzipped with `Vary: Accept-Encoding` and that two pages hold 50 chirps
  each.
- **Runs.** Three rounds; in each, every app ran the ramp profile
  (Daravel, Laravel PHP, Laravel Go, Laravel Rust, one after the other),
  then every app the steady profile. Every run had a fresh MySQL, a fresh
  app (migrated and seeded by its own migrations, as the post's deploy
  commands do) and a fresh proxy. A one-minute steady run of each app
  checked the setup first: every k6 check passed for the four.
- **Metrics**, as the upstream README computes them
  (`bench/bin/chirper_summary.dart`, tested on a synthetic sample file):
  k6's samples are cut into non-overlapping 10-second windows from the
  run's start, and only full windows count. **Ramp**: among the windows
  without an HTTP failure, the one with the most successful requests (the
  earliest on a tie); its successful requests per second and the
  p50/p95/p99 of its request durations. **Steady**: the window with the
  most successful requests, and the p50/p95/p99 of its request durations
  (the upstream README counts failures in them). Percentiles are
  interpolated at `(n - 1) × p / 100`. **CPU** is the app container's
  highest CPU use between two one-second cgroup samples, in percent of its
  one core; **RAM** is its highest memory use during the run as
  `docker stats` counts it (`memory.current` less the inactive file
  cache), in MiB.

## What differs from the post

- **Machine.** One x86_64 Linux machine with Docker, every container
  pinned to cores of its own (`--cpuset-cpus`), none shared between them:
  the app 1 core and 4 GiB (Cloud: 1 vCPU / 4 GiB), MySQL 2 cores and
  4 GiB (Cloud: its own MySQL 8.4 Pro 4 GiB cluster), k6 2 cores and 8 GiB
  (Cloud: a separate 2 vCPU / 8 GiB arm64 instance), and the proxy 2 cores.
  The machine is shared with other work; the other logical CPU of each
  physical core used was not reserved, and other processes of the host
  could still be scheduled on the pinned cores. The proxy's CPU was not
  sampled.
- **The edge.** Cloud gzips at its edge, behind TLS. Here one Caddy 2.11.9
  (`encode gzip` for every response size, `Vary: Accept-Encoding`, no
  cache) sits in front of every app, on its own cores, over plain HTTP on
  a private Docker network. There is no TLS anywhere and no network
  between machines, so latencies are lower than over Cloud's network.
- **The generator** runs on the same machine (on its own cores), on amd64
  instead of arm64.
- **Builds.** Docker images with the post's build commands and pinned
  toolchains (Go 1.27.4, Rust 1.99.1, PHP 8.5.13 with FrankenPHP 1.14.1)
  instead of Cloud's runtimes. Laravel PHP's `config:cache` and
  `route:cache` run when its container starts (with the run's
  environment), then its migrations, then
  `php artisan octane:start --server=frankenphp`; `OCTANE_WORKERS` reaches
  FrankenPHP through the app's own `config/octane.php`, as on Cloud.
- **CPU and memory** come from the container's cgroup every second instead
  of Cloud's metrics dashboard, whose sampling the upstream README says
  can smooth short peaks; a one-second peak here can be higher than the
  dashboard would show.
- **Fewer frameworks.** Rocket, Beego, Django and Rails were not run.

## Results

Median of three runs, with the lowest and highest run in brackets; each
column's median is taken on its own, so two columns of a row can come
from different runs. Every one of the 24 runs completed (k6 exit code 0),
with the 10 authors and 200 chirps in place and none of the apps
restarted or killed for memory.

### Ramp, 1 to 2 000 requests per second over 20 minutes

The best full 10-second window without an HTTP failure. RPS: successful
requests per second in it; p50/p95/p99 in ms; RAM: the app's highest
memory during the run, in MiB.

| Framework | RPS | p50 | p95 | p99 | RAM |
| --- | --: | --: | --: | --: | --: |
| Daravel 1.28.2 | 259 [259–259] | 10 [10–10] | 18 [17–18] | 20 [19–24] | 528 [527–533] |
| Laravel Go | 2002 [1992–2018] | 8 [2–11] | 41 [23–198] | 67 [31–418] | 22 [15–153] |
| Laravel PHP | 156 [155–157] | 757 [665–1745] | 1265 [1207–2254] | 1290 [1257–2302] | 225 [224–227] |
| Laravel Rust | 1991 [1990–1991] | 1 [1–9] | 16 [13–55] | 29 [22–78] | 18 [17–42] |

### Steady, 50 requests per second for 5 minutes

The busiest full 10-second window. p50/p95/p99 in ms; CPU: the app's
highest CPU use during the run, in % of its one core; RAM: its highest
memory, in MiB.

| Framework | p50 | p95 | p99 | CPU | RAM |
| --- | --: | --: | --: | --: | --: |
| Daravel 1.28.2 | 13 [13–13] | 33 [33–34] | 35 [34–36] | 47.8 [47.6–49.5] | 31 [30–31] |
| Laravel Go | 3 [3–3] | 5 [5–6] | 7 [6–7] | 6.4 [6.4–7.1] | 9 [9–9] |
| Laravel PHP | 10 [10–11] | 30 [28–31] | 42 [29–42] | 59.7 [49.2–63.5] | 95 [95–95] |
| Laravel Rust | 3 [3–3] | 4 [4–4] | 5 [5–5] | 4.9 [4.8–5.0] | 8 [8–8] |

### The post's numbers, for context only

Laravel Cloud, 1 vCPU / 4 GiB per app, its own network and edge, as the
post published them for these three apps. They are not comparable with
the tables above (another machine, network, TLS and generator), and are
not mixed with them.

| Ramp (post) | RPS | p50 | p95 | p99 | RAM |
| --- | --: | --: | --: | --: | --: |
| Laravel Rust | 1,774 | 65 | 112 | 137 | 179M |
| Laravel Go | 1,294 | 120 | 220 | 299 | 380M |
| Laravel PHP | 97 | 1,995 | 2,634 | 2,707 | 481M |

| Steady 50 RPS (post) | p50 | p95 | p99 | CPU | RAM |
| --- | --: | --: | --: | --: | --: |
| Laravel Go | 58 | 96 | 100 | 7.2% | 180M |
| Laravel Rust | 62 | 93 | 117 | 4.2% | 16M |
| Laravel PHP | 78 | 111 | 127 | 52.4% | 134M |

## What the runs show

- **Laravel Go and Laravel Rust reached the end of the ramp.** Their best
  windows are in the last 30 seconds, at about 2 000 successful requests a
  second, the most the profile offers: here the number is the profile's
  ceiling, not theirs (on Cloud they peaked at 1,294 and 1,774). Laravel
  Rust had no HTTP failure in any run; Laravel Go had 4 in round 2 (k6
  timeouts) and none in the others. Near the end, k6 used up to 157-194 %
  of its two cores and dropped up to 13 759 arrivals in a run (Laravel Go,
  round 2; 85 and 400 in two other runs), so the generator was close to
  its own limit as well.
- **Daravel's best window was the one from 150 s in all three rounds,
  at 259 successful requests a second** (p50 10 ms, p95 17-18 ms, p99
  19-24 ms), with its core at about 96.5 % in that window. Beyond that
  rate it fell behind: requests queued, the rest of each run ended in
  about 277 000 k6 timeouts (5 s) and 38 600-41 000 `502` answers from
  the proxy, the app logged `PoolExhaustedException` ("No connection of
  the pool became free within" 10 s; its pool has 10), and its memory
  rose to 527-533 MiB. Load shedding (`HTTP_MAX_QUEUE_DELAY`,
  `HTTP_MAX_IN_FLIGHT`) is off by default and was not used.
- **Laravel PHP's best window was at 100-110 s, at 155-157 requests a
  second**, with p50 665-1 745 ms (the post: 97 at 1,995 ms on Cloud).
  FrankenPHP was set to 4 workers (`OCTANE_WORKERS=4`, read by
  Laravel's `config/octane.php`); the count read from its admin API during
  a run was not saved.
- **At 50 requests a second** all four answered every request. Daravel's
  p50/p95/p99 were 13/33/35 ms, Laravel PHP's 10/30/42 ms, Laravel Go's
  and Rust's 3/5/7 and 3/4/5 ms. Daravel's highest one-second CPU was
  47.6-49.5 % of its core (Laravel PHP 49.2-63.5 %), and its CPU over the
  whole run 40.5-43.6 % (Laravel PHP 35.5-38.7 %, Laravel Go 5.4-5.6 %,
  Laravel Rust 4.1-4.2 %): about 8 ms of CPU per request at 50 a second,
  against about 3.7 ms per request at 259 a second in the ramp. Daravel
  held 30-31 MiB at 50 a second, Laravel PHP 95 MiB.

## Every run

"Window" is the window the tables use; the CPU and memory columns are the
app's (RAM as `docker stats` counts it, RSS its anonymous memory), then
the highest CPU of MySQL and of k6 (k6 has two cores, so up to 200 %);
the last three columns count the whole run.

| Profile | App | Round | Window start | RPS | Dropped (window) | Failed checks (window) | p50 | p95 | p99 | CPU % | mean CPU % | RAM MiB | RSS MiB | MySQL CPU % | k6 CPU % | HTTP failures (run) | Dropped (run) | Failed checks (run) |
| --- | --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| ramp | Daravel 1.28.2 | 1 | 150 s | 258.6 | 0 | 0 | 10.2 | 17.8 | 24.1 | 100.3 | 94.4 | 527 | 494 | 11.5 | 67.6 | 319054 | 852297 | 638108 |
| ramp | Laravel Go | 1 | 1190 s | 1992.1 | 0 | 0 | 2.0 | 22.9 | 31.5 | 84.4 | 45.1 | 15 | 14 | 78.9 | 172.2 | 0 | 0 | 0 |
| ramp | Laravel PHP | 1 | 100 s | 156.3 | 19 | 0 | 664.5 | 1207.1 | 1257.3 | 100.2 | 96.3 | 227 | 200 | 11.9 | 63.4 | 313669 | 868928 | 627338 |
| ramp | Laravel Rust | 1 | 1190 s | 1991.1 | 0 | 0 | 1.0 | 13.3 | 21.8 | 80.3 | 42.3 | 17 | 17 | 58.6 | 157.3 | 0 | 0 | 0 |
| steady | Daravel 1.28.2 | 1 | 10 s | 50.0 | 0 | 0 | 13.0 | 33.4 | 34.3 | 47.6 | 43.6 | 30 | 29 | 4.4 | 15.6 | 0 | 0 | 0 |
| steady | Laravel Go | 1 | 10 s | 50.0 | 0 | 0 | 3.0 | 5.1 | 6.2 | 6.4 | 5.6 | 9 | 7 | 5.3 | 14.3 | 0 | 0 | 0 |
| steady | Laravel PHP | 1 | 10 s | 50.0 | 0 | 0 | 10.4 | 27.5 | 28.6 | 49.2 | 35.5 | 95 | 71 | 4.9 | 14.8 | 0 | 0 | 0 |
| steady | Laravel Rust | 1 | 10 s | 50.0 | 0 | 0 | 2.6 | 4.1 | 5.2 | 5.0 | 4.2 | 8 | 7 | 4.4 | 14.8 | 0 | 0 | 0 |
| ramp | Daravel 1.28.2 | 2 | 150 s | 258.7 | 0 | 0 | 10.3 | 17.0 | 18.8 | 100.3 | 94.4 | 528 | 494 | 12.1 | 67.1 | 316217 | 853078 | 632434 |
| ramp | Laravel Go | 2 | 1170 s | 2017.9 | 0 | 0 | 7.7 | 197.7 | 418.2 | 100.2 | 47.1 | 153 | 148 | 78.7 | 194.2 | 4 | 13759 | 8 |
| ramp | Laravel PHP | 2 | 100 s | 156.6 | 25 | 0 | 757.0 | 1264.6 | 1290.0 | 100.2 | 96.3 | 224 | 196 | 11.5 | 60.1 | 313284 | 868917 | 626568 |
| ramp | Laravel Rust | 2 | 1190 s | 1991.1 | 0 | 0 | 1.0 | 15.7 | 29.3 | 69.2 | 42.1 | 18 | 17 | 61.8 | 162.6 | 0 | 0 | 0 |
| steady | Daravel 1.28.2 | 2 | 10 s | 50.0 | 0 | 0 | 13.0 | 33.5 | 35.8 | 49.5 | 40.5 | 31 | 30 | 5.0 | 16.0 | 0 | 0 | 0 |
| steady | Laravel Go | 2 | 10 s | 50.0 | 0 | 0 | 2.6 | 5.5 | 7.0 | 6.4 | 5.4 | 9 | 8 | 4.4 | 15.0 | 0 | 0 | 0 |
| steady | Laravel PHP | 2 | 10 s | 50.0 | 0 | 0 | 10.8 | 31.4 | 42.4 | 63.5 | 36.5 | 95 | 71 | 5.4 | 15.0 | 0 | 0 | 0 |
| steady | Laravel Rust | 2 | 10 s | 50.0 | 0 | 0 | 2.6 | 4.3 | 5.1 | 4.8 | 4.2 | 8 | 7 | 4.3 | 14.8 | 0 | 0 | 0 |
| ramp | Daravel 1.28.2 | 3 | 150 s | 258.6 | 0 | 0 | 10.5 | 17.8 | 20.2 | 100.3 | 94.3 | 533 | 500 | 12.0 | 67.0 | 316492 | 852771 | 632984 |
| ramp | Laravel Go | 3 | 1190 s | 2002.0 | 0 | 0 | 11.1 | 41.4 | 66.9 | 95.5 | 45.7 | 22 | 21 | 79.5 | 185.0 | 0 | 85 | 0 |
| ramp | Laravel PHP | 3 | 110 s | 155.4 | 185 | 0 | 1745.3 | 2253.7 | 2301.6 | 100.2 | 96.2 | 225 | 197 | 11.2 | 67.5 | 314209 | 868917 | 628418 |
| ramp | Laravel Rust | 3 | 1190 s | 1990.0 | 0 | 0 | 9.1 | 54.5 | 77.7 | 99.8 | 39.7 | 42 | 41 | 59.8 | 193.6 | 0 | 400 | 0 |
| steady | Daravel 1.28.2 | 3 | 10 s | 50.0 | 0 | 0 | 13.1 | 33.7 | 34.6 | 47.8 | 40.5 | 31 | 30 | 4.2 | 14.7 | 0 | 0 | 0 |
| steady | Laravel Go | 3 | 10 s | 50.1 | 0 | 0 | 2.8 | 5.1 | 6.9 | 7.1 | 5.5 | 9 | 7 | 4.2 | 15.4 | 0 | 0 | 0 |
| steady | Laravel PHP | 3 | 60 s | 50.1 | 0 | 0 | 10.5 | 30.2 | 42.3 | 59.7 | 38.7 | 95 | 70 | 5.6 | 14.4 | 0 | 0 | 0 |
| steady | Laravel Rust | 3 | 10 s | 50.0 | 0 | 0 | 2.6 | 4.0 | 5.0 | 4.9 | 4.1 | 8 | 7 | 4.3 | 14.5 | 0 | 0 | 0 |

The one-minute smoke runs (steady profile, k6 stopped after 60 seconds,
`smoke/`), which checked the setup before the rounds:

| Profile | App | Round | Window start | RPS | Dropped (window) | Failed checks (window) | p50 | p95 | p99 | CPU % | mean CPU % | RAM MiB | RSS MiB | MySQL CPU % | k6 CPU % | HTTP failures (run) | Dropped (run) | Failed checks (run) |
| --- | --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| steady | Daravel 1.28.2 | 0 | 50 s | 50.1 | 0 | 0 | 13.0 | 33.9 | 34.8 | 47.4 | 41.7 | 18 | 17 | 4.4 | 14.3 | 0 | 0 | 0 |
| steady | Laravel Go | 0 | 10 s | 50.0 | 0 | 0 | 2.9 | 4.6 | 5.9 | 6.6 | 5.7 | 9 | 7 | 5.6 | 14.8 | 0 | 0 | 0 |
| steady | Laravel PHP | 0 | 10 s | 50.0 | 0 | 0 | 11.8 | 32.0 | 41.8 | 55.4 | 38.6 | 96 | 71 | 5.5 | 15.2 | 0 | 0 | 0 |
| steady | Laravel Rust | 0 | 10 s | 50.0 | 0 | 0 | 2.5 | 3.9 | 4.4 | 5.0 | 4.2 | 8 | 7 | 3.9 | 15.1 | 0 | 0 | 0 |

## Files

- `runs/<round>/<profile>/<app>/`: k6's end-of-run summary
  (`summary.txt`), the run's start and end (`start-utc.txt`,
  `end-utc.txt`), the computed metrics (`metrics.json`), the cgroup samples
  of the app, MySQL and k6 every second (`stats-*.csv.gz`: time in ms, CPU
  time in µs, `memory.current`, `anon`, `inactive_file` in bytes), the
  dataset counts and the headers of one feed response through the proxy.
  k6's raw samples (2-192 MB of gzip a run) and its HTML report are not
  kept, nor the copy of Laravel's `benchmark.js` each run used.
  The apps' logs are not kept either: Daravel's holds the private address
  of the proxy container. The `PoolExhaustedException` above comes from
  them: of the last 200 lines of each Daravel ramp log, 198, 200 and 200
  (rounds 1, 2 and 3) are that exception.
- `smoke/<app>/`: the same for the one-minute runs.
- `summary.json`: every run's metrics and the medians, as
  `dart run bin/chirper_summary.dart <out> --json=summary.json` writes them
  (it reads the `metrics.json` files when the samples are gone).
- `environment.txt`: versions, image digests and container limits.
