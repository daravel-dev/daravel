# Daravel and Laravel under load

```text
date:        2026-12-31T02:45:47Z
commit:      1c1a5868b6119dbd76e3af99a9dbaa1db59e392c
daravel:     1.36.2
cpu:         Neoverse-V3
cores:       4 (4 threads)
memory:      15Gi
virtualised: microsoft
governor:    n/a
kernel:      Linux 7.0.0-1020-azure
docker:      28.0.4
dart:        Dart SDK version: 3.14.5 (stable) (Tue Dec 22 00:00:35 2026 -0800) on "linux_arm64" (dart@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef)
php:         8.4.28 (opcache.enable=1, opcache.jit=disable)
frankenphp:  FrankenPHP v1.14.1 PHP 8.4.28 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE=
laravel:     Laravel Framework 12.78.0
octane:      v2.28.0
laravel go:  v0.2.0 (golang:1.27.4-alpine3.23)
laravel rust: 0.2.0 (rust:1.99.1-slim-trixie)
postgres:    postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1) (postgres@sha256:00bac32e99d4924150fa2a55aa5ae7ef0cea493b04f9484af55219ca20152a57)
oha:         oha 1.16.0 (oha-linux-arm64, sha256 99a790eb8c3e0fea…)
settings:    RUNS=5 DURATION=5s WORKERS=1 CURVE=16,64,256 CURVE_SCENARIOS=1,2 PG_SCENARIOS=2,3,4,11,12 OVERLOAD_CONNECTIONS=512 MAX_IN_FLIGHT=32 MAX_QUEUE_DELAY=50ms NOFILE=65536:524288 ENGINES=io,native BEFORE=v1.27.15
cpus:        servers 0, load generators 1,2,3
load before: 3.65 2.14 0.89
containers:  0 running before the run
```

## Throughput (SQLite)

Every server reads one SQLite file on the same disk. Laravel Go and Laravel Rust are betas, at the versions the environment above names; neither has a package like Sanctum, so the token check of their token scenario is code of the benchmark application. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. The ratio is that of Daravel on dart:io, its default engine. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 146 500 req/s (145 201–146 879), p99 969 µs | 40 802 req/s (40 733–40 818), p99 1.9 ms | 27 310 req/s (27 289–27 377), p99 2.6 ms | 2 236 req/s (2 220–2 244), p99 34 ms | 812 req/s (811–813), p99 88 ms | 41 558 req/s (41 431–41 608), p99 2.4 ms | 100 466 req/s (100 072–100 880), p99 927 µs | 18.2× |
| JSON + one query | 53 053 req/s (52 696–53 575), p99 1.8 ms | 24 816 req/s (24 774–24 877), p99 2.9 ms | 17 296 req/s (17 274–17 358), p99 4.0 ms | 1 522 req/s (1 519–1 526), p99 47 ms | 454 req/s (424–454), p99 151 ms | 17 133 req/s (17 106–17 151), p99 4.9 ms | 47 708 req/s (47 579–47 748), p99 1.4 ms | 16.3× |
| validation + insert | 16 092 req/s (16 069–16 223), p99 13 ms | 11 546 req/s (8 507–11 768), p99 16 ms | 9 580 req/s (9 478–9 632), p99 16 ms | 992 req/s (978–996), p99 76 ms | 368 req/s (366–370), p99 185 ms | 6 951 req/s (6 902–6 987), p99 272 ms | 13 056 req/s (12 835–13 151), p99 22 ms | 11.6× |
| eager loading (20 posts) | 2 994 req/s (2 835–3 002), p99 39 ms | 2 894 req/s (2 876–2 905), p99 22 ms | 1 608 req/s (1 606–1 610), p99 44 ms | 292 req/s (291–292), p99 224 ms | 197 req/s (197–197), p99 342 ms | 1 650 req/s (1 640–1 653), p99 1209 ms | 1 764 req/s (1 709–1 772), p99 49 ms | 9.9× |
| rate limited route | 98 652 req/s (97 577–100 495), p99 1.0 ms | 33 479 req/s (33 420–33 711), p99 2.2 ms | 24 513 req/s (24 428–24 592), p99 2.9 ms | 1 712 req/s (1 704–1 717), p99 43 ms | 701 req/s (701–705), p99 101 ms | 33 106 req/s (32 896–33 191), p99 3.0 ms | 70 931 req/s (70 554–71 122), p99 1.0 ms | 19.6× |
| token + rate limit + cache | 24 783 req/s (24 375–24 827), p99 4.1 ms | 15 044 req/s (14 970–15 120), p99 4.7 ms | – | 936 req/s (932–937), p99 74 ms | 360 req/s (359–361), p99 188 ms | 10 371 req/s (10 357–10 390), p99 138 ms | 26 808 req/s (26 684–26 864), p99 2.6 ms | 16.1× |
| login (bcrypt) | 18 req/s (18–18), p99 3475 ms | 18 req/s (18–18), p99 3477 ms | 18 req/s (18–18), p99 3495 ms | 18 req/s (18–18), p99 3536 ms | 18 req/s (18–18), p99 3626 ms | 17 req/s (17–17), p99 4241 ms | 19 req/s (19–19), p99 3411 ms | 1.0× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| JSON + one query | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| validation + insert | 0.7 | 0.9 | 0.9 | 1.0 | 1.0 | 0.9 | 1.0 |
| eager loading (20 posts) | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| rate limited route | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |
| token + rate limit + cache | 1.0 | 1.0 | – | 1.0 | 1.0 | 1.0 | 1.0 |
| login (bcrypt) | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 | 1.0 |

## Throughput (PostgreSQL)

The scenarios that query, against one PostgreSQL server on the servers' cores, as a database on the same machine would be. Daravel keeps a pool of 4 connections per isolate; Octane one connection per worker; classic connects for every request. Laravel Go and Laravel Rust keep their default pool, 10 connections for the process at any worker count. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. The ratio is that of Daravel on dart:io, its default engine. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 26 738 req/s (26 531–27 023), p99 3.3 ms | 10 046 req/s (9 925–10 067), p99 7.4 ms | 6 051 req/s (6 021–6 085), p99 12 ms | 1 097 req/s (1 076–1 097), p99 64 ms | 199 req/s (194–200), p99 331 ms | 14 287 req/s (14 070–14 405), p99 9.5 ms | 26 781 req/s (26 754–26 871), p99 3.4 ms | 9.2× |
| validation + insert | 6 499 req/s (6 261–6 536), p99 10 ms | 5 004 req/s (4 600–5 034), p99 14 ms | 2 751 req/s (2 673–2 770), p99 25 ms | 707 req/s (702–710), p99 96 ms | 178 req/s (171–181), p99 391 ms | 4 408 req/s (4 289–4 421), p99 54 ms | 5 502 req/s (5 188–5 601), p99 12 ms | 7.1× |
| eager loading (20 posts) | 2 499 req/s (2 484–2 501), p99 32 ms | 1 740 req/s (1 734–1 757), p99 44 ms | 648 req/s (619–653), p99 114 ms | 255 req/s (253–256), p99 257 ms | 114 req/s (111–116), p99 573 ms | 1 738 req/s (922–1 756), p99 303 ms | 1 221 req/s (1 212–3 217), p99 69 ms | 6.8× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 0.5 | 0.6 | 0.7 | 0.9 | 0.5 | 0.8 | 0.6 |
| validation + insert | 0.5 | 0.6 | 0.6 | 0.8 | 0.5 | 0.6 | 0.5 |
| eager loading (20 posts) | 0.7 | 0.7 | 0.8 | 0.9 | 0.6 | 0.8 | 0.3 |

## Overload, open loop (Daravel, SQLite)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections, 79 049 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 73 991 req/s | 2316 ms | 0.0% | 146 992 |
| none set: the default in production | 74 713 req/s | 2265 ms | 0.0% | 130 376 |
| `HTTP_MAX_IN_FLIGHT` | 39 888 req/s | 5.4 ms | 49.7% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 39 093 req/s | 5.2 ms | 50.6% | 0 |

### Daravel, dart:io, 1 worker, 512 connections, 37 250 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 33 507 req/s | 2477 ms | 0.0% | 99 004 |
| none set: the default in production | 33 764 req/s | 2419 ms | 0.0% | 78 800 |
| `HTTP_MAX_IN_FLIGHT` | 34 294 req/s | 2336 ms | 0.0% | 65 554 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 33 859 req/s | 2430 ms | 0.0% | 81 472 |

## Overload, open loop (Daravel, PostgreSQL)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections, 39 959 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 36 379 req/s | 2425 ms | 0.0% | 90 482 |
| none set: the default in production | 33 216 req/s | 2815 ms | 0.0% | 168 568 |
| `HTTP_MAX_IN_FLIGHT` | 21 007 req/s | 5.6 ms | 47.4% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 20 620 req/s | 5.5 ms | 48.5% | 0 |

### Daravel, dart:io, 1 worker, 512 connections, 15 029 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 10 936 req/s | 3325 ms | 0.0% | 101 085 |
| none set: the default in production | 11 307 req/s | 3173 ms | 1.1% | 91 196 |
| `HTTP_MAX_IN_FLIGHT` | 9 724 req/s | 9.0 ms | 35.3% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 9 578 req/s | 9.0 ms | 36.4% | 0 |

## Overload, closed loop (Daravel, SQLite)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 52 476 req/s | 15 ms | 0.0% | 0 |
| none set: the default in production | 51 604 req/s | 15 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 11 156 req/s | 8.0 ms | 91.5% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 11 031 req/s | 7.9 ms | 91.5% | 0 |

### Daravel, dart:io, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 23 390 req/s | 23 ms | 0.0% | 0 |
| none set: the default in production | 23 140 req/s | 23 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 23 309 req/s | 23 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 23 235 req/s | 23 ms | 0.0% | 0 |

## Overload, closed loop (Daravel, PostgreSQL)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 25 990 req/s | 22 ms | 0.0% | 0 |
| none set: the default in production | 23 754 req/s | 23 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 4 269 req/s | 15 ms | 96.6% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 4 284 req/s | 15 ms | 96.5% | 0 |

### Daravel, dart:io, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 7 887 req/s | 78 ms | 0.0% | 0 |
| none set: the default in production | 8 042 req/s | 74 ms | 1.8% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 540 req/s | 72 ms | 99.1% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 384 req/s | 76 ms | 99.4% | 0 |

## Saturation curve

The same scenario at a growing number of keep-alive connections. Throughput that stops growing while p99 climbs is the saturation point; errors are responses ≥ 400 and failed connections. One run at each number of connections.

### GET /ping, 1 worker

| Connections | dart:io | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 16 | 40 176 req/s, p99 456 µs | 132 440 req/s, p99 594 µs | 41 811 req/s, p99 496 µs | 28 513 req/s, p99 661 µs | 2 246 req/s, p99 11 ms | 812 req/s, p99 29 ms | 46 060 req/s, p99 909 µs | 99 658 req/s, p99 204 µs |
| 64 | 40 152 req/s, p99 1.8 ms | 144 586 req/s, p99 842 µs | 40 601 req/s, p99 1.9 ms | 27 358 req/s, p99 2.6 ms | 2 229 req/s, p99 34 ms | 810 req/s, p99 89 ms | 42 012 req/s, p99 2.4 ms | 100 774 req/s, p99 975 µs |
| 256 | 38 858 req/s, p99 7.0 ms | 151 662 req/s, p99 2.7 ms | 38 870 req/s, p99 7.6 ms | 27 049 req/s, p99 10 ms | 2 194 req/s, p99 123 ms | 808 req/s, p99 328 ms | 40 833 req/s, p99 74 ms | 100 661 req/s, p99 3.3 ms |

### JSON + one query, 1 worker

| Connections | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: | --: | --: |
| 16 | 51 910 req/s, p99 406 µs | 25 176 req/s, p99 811 µs | 17 917 req/s, p99 1.0 ms | 1 534 req/s, p99 15 ms | 452 req/s, p99 44 ms | 17 797 req/s, p99 2.0 ms | 47 637 req/s, p99 382 µs |
| 64 | 53 007 req/s, p99 1.8 ms | 24 593 req/s, p99 2.9 ms | 17 569 req/s, p99 4.1 ms | 1 521 req/s, p99 48 ms | 452 req/s, p99 151 ms | 17 108 req/s, p99 5.7 ms | 47 903 req/s, p99 1.4 ms |
| 256 | 52 005 req/s, p99 7.7 ms | 23 812 req/s, p99 16 ms | 17 064 req/s, p99 16 ms | 1 514 req/s, p99 176 ms | 452 req/s, p99 578 ms | 17 433 req/s, p99 649 ms | 46 805 req/s, p99 6.8 ms |

## Cross-check with oha

The same servers measured by [oha](https://github.com/hatoo/oha), a load generator written in Rust, next to this harness's median. A ratio near 1.0 means the numbers above are not an artefact of the Dart load generator.

| Scenario | Server | Harness | oha | oha ÷ harness | p99 harness | p99 oha | Not 2xx |
| :-- | :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | Daravel, native engine, 1 worker, 64 connections | 146 500 req/s | 148 794 req/s | 1.016 | 969 µs | 615 µs | 0 |
| JSON + one query | Daravel, native engine, 1 worker, 64 connections | 53 053 req/s | 52 566 req/s | 0.991 | 1.8 ms | 2.2 ms | 0 |
| eager loading (20 posts) | Daravel, native engine, 1 worker, 64 connections | 2 994 req/s | 2 912 req/s | 0.973 | 39 ms | 42 ms | 0 |
| GET /ping | Daravel, dart:io, 1 worker, 64 connections | 40 802 req/s | 39 485 req/s | 0.968 | 1.9 ms | 1.9 ms | 0 |
| JSON + one query | Daravel, dart:io, 1 worker, 64 connections | 24 816 req/s | 24 666 req/s | 0.994 | 2.9 ms | 3.0 ms | 0 |
| eager loading (20 posts) | Daravel, dart:io, 1 worker, 64 connections | 2 894 req/s | 2 871 req/s | 0.992 | 22 ms | 23 ms | 0 |
| GET /ping | Laravel Go, 1 worker, 64 connections | 41 558 req/s | 40 837 req/s | 0.983 | 2.4 ms | 2.5 ms | 0 |
| JSON + one query | Laravel Go, 1 worker, 64 connections | 17 133 req/s | 17 077 req/s | 0.997 | 4.9 ms | 4.9 ms | 0 |
| eager loading (20 posts) | Laravel Go, 1 worker, 64 connections | 1 650 req/s | 1 637 req/s | 0.992 | 1209 ms | 1210 ms | 0 |
| GET /ping | Laravel Octane, 1 worker, 64 connections | 2 236 req/s | 2 238 req/s | 1.001 | 34 ms | 33 ms | 0 |
| JSON + one query | Laravel Octane, 1 worker, 64 connections | 1 522 req/s | 1 533 req/s | 1.007 | 47 ms | 47 ms | 0 |
| eager loading (20 posts) | Laravel Octane, 1 worker, 64 connections | 292 req/s | 292 req/s | 1.0 | 224 ms | 224 ms | 0 |
| GET /ping | Laravel Rust, 1 worker, 64 connections | 100 466 req/s | 102 189 req/s | 1.017 | 927 µs | 678 µs | 0 |
| JSON + one query | Laravel Rust, 1 worker, 64 connections | 47 708 req/s | 46 018 req/s | 0.965 | 1.4 ms | 1.5 ms | 0 |
| eager loading (20 posts) | Laravel Rust, 1 worker, 64 connections | 1 764 req/s | 1 765 req/s | 1.001 | 49 ms | 48 ms | 0 |

## Noise

The same build of Daravel on dart:io, measured first and last in every run, with every other server between: how much more or less the second measurement gave. What two servers differ by less than this says nothing.

| Scenario | Median | Lowest to highest |
| :-- | --: | --: |
| GET /ping, 1 worker | +0.5% | −3.0% to +1.7% |
| JSON + one query, 1 worker | +0.3% | −1.2% to +1.4% |
