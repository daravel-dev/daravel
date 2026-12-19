# Daravel and Laravel under load

```text
date:        2026-12-07T07:11:05Z
commit:      30af714802cb4bc62b96882a2edff17f83f4579d
daravel:     1.27.15
cpu:         AMD EPYC, 24 cores / 48 threads, bare metal
dart:        Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "linux_x64" (dart@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591)
php:         8.4.28 (opcache.enable=1, opcache.jit=disable)
frankenphp:  FrankenPHP v1.14.1 PHP 8.4.28 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE=
laravel:     Laravel Framework 12.75.0
octane:      v2.26.0
laravel go:  v0.2.0 (golang:1.27.4-alpine3.23)
laravel rust: 0.2.0 (rust:1.99.1-slim-trixie)
postgres:    postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1) (postgres@sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9)
oha:         oha 1.16.0 (oha-linux-amd64, sha256 620bb9e16fb53eab…)
settings:    RUNS=5 DURATION=10s WORKERS=4 CURVE=16,64,256,1024 CURVE_SCENARIOS=1,2 PG_SCENARIOS=2,3,4,11,12 OVERLOAD_CONNECTIONS=512 MAX_IN_FLIGHT=32 MAX_QUEUE_DELAY=50ms NOFILE=65536:524288
cpus:        servers 4-7, load generators 8-23,32-47
```

## Throughput (SQLite)

Every server reads one SQLite file on the same disk. Laravel Go and Laravel Rust are betas, at the versions the environment above names; neither has a package like Sanctum, so the token check of their token scenario is code of the benchmark application. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 16 209 req/s (15 976–16 503), p99 3.8 ms | 1 835 req/s (1 813–1 839), p99 28 ms | – | 30 145 req/s (29 758–30 675), p99 2.9 ms | 58 218 req/s (57 828–59 423), p99 1.6 ms | 8.8× |
| JSON + one query | 8 062 req/s (7 908–8 129), p99 6.7 ms | 1 278 req/s (1 262–1 300), p99 39 ms | – | 8 251 req/s (8 218–8 326), p99 7.5 ms | 33 023 req/s (32 128–34 150), p99 2.2 ms | 6.3× |
| validation + insert | 4 436 req/s (4 373–4 459), p99 26 ms | 798 req/s (794–802), p99 67 ms | – | 3 901 req/s (3 882–3 925), p99 232 ms | 7 116 req/s (6 866–7 195), p99 38 ms | 5.6× |
| eager loading (20 posts) | 1 353 req/s (1 349–1 381), p99 42 ms | 252 req/s (251–252), p99 193 ms | – | 1 430 req/s (1 421–1 437), p99 799 ms | 1 979 req/s (1 975–2 013), p99 27 ms | 5.4× |
| rate limited route | 14 942 req/s (14 872–15 039), p99 3.8 ms | 1 397 req/s (1 381–1 405), p99 36 ms | – | 22 940 req/s (22 823–23 045), p99 3.5 ms | 43 775 req/s (43 451–45 593), p99 1.8 ms | 10.7× |
| token + rate limit + cache | 4 681 req/s (4 614–4 710), p99 11 ms | 763 req/s (760–767), p99 71 ms | – | 5 638 req/s (5 630–5 644), p99 11 ms | 17 430 req/s (17 248–17 743), p99 3.4 ms | 6.1× |
| login (bcrypt) | 80 req/s (80–80), p99 1073 ms | 20 req/s (20–20), p99 2450 ms | – | 18 req/s (18–18), p99 3677 ms | 68 req/s (68–68), p99 947 ms | 4.0× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: |
| GET /ping | 1.1 | 1.6 | – | 1.0 | 1.0 |
| JSON + one query | 1.1 | 1.5 | – | 1.0 | 1.6 |
| validation + insert | 1.1 | 1.3 | – | 1.0 | 1.4 |
| eager loading (20 posts) | 1.1 | 1.1 | – | 1.0 | 2.7 |
| rate limited route | 1.1 | 1.5 | – | 1.0 | 1.0 |
| token + rate limit + cache | 1.1 | 1.3 | – | 1.0 | 1.7 |
| login (bcrypt) | 4.0 | 1.0 | – | 1.0 | 4.0 |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 47 914 req/s (46 708–48 318), p99 3.9 ms | 5 244 req/s (5 186–5 315), p99 16 ms | 2 153 req/s (2 130–2 158), p99 33 ms | 72 078 req/s (71 696–72 835), p99 3.3 ms | 174 270 req/s (169 431–175 484), p99 831 µs | 9.1× |
| JSON + one query | 27 425 req/s (26 496–28 255), p99 4.3 ms | 3 894 req/s (3 872–3 898), p99 17 ms | 1 368 req/s (1 359–1 372), p99 45 ms | 27 417 req/s (27 375–28 091), p99 16 ms | 62 004 req/s (61 548–62 434), p99 1.8 ms | 7.0× |
| validation + insert | 3 374 req/s (3 129–3 744), p99 96 ms | 2 412 req/s (2 405–2 422), p99 26 ms | 1 090 req/s (1 080–1 098), p99 58 ms | 6 565 req/s (6 542–6 602), p99 39 ms | 8 246 req/s (8 204–8 284), p99 24 ms | 1.4× |
| eager loading (20 posts) | 3 887 req/s (3 871–3 945), p99 25 ms | 908 req/s (906–910), p99 57 ms | 594 req/s (591–596), p99 92 ms | 4 122 req/s (4 078–4 147), p99 26 ms | 1 605 req/s (1 557–1 640), p99 35 ms | 4.3× |
| rate limited route | 39 985 req/s (39 762–40 402), p99 3.9 ms | 4 140 req/s (4 106–4 166), p99 17 ms | 1 896 req/s (1 892–1 906), p99 35 ms | 59 909 req/s (59 044–60 709), p99 4.1 ms | 123 083 req/s (118 908–124 955), p99 1.7 ms | 9.7× |
| token + rate limit + cache | 13 825 req/s (13 363–13 860), p99 8.8 ms | 2 499 req/s (2 484–2 507), p99 24 ms | 1 065 req/s (1 064–1 072), p99 54 ms | 17 626 req/s (17 542–17 707), p99 18 ms | 31 904 req/s (31 592–32 283), p99 3.4 ms | 5.5× |
| login (bcrypt) | 80 req/s (80–80), p99 1019 ms | 78 req/s (78–78), p99 649 ms | 75 req/s (75–75), p99 689 ms | 70 req/s (70–70), p99 1074 ms | 68 req/s (68–69), p99 890 ms | 1.0× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: |
| GET /ping | 3.2 | 3.8 | 4.0 | 3.3 | 3.5 |
| JSON + one query | 3.7 | 3.9 | 4.0 | 3.6 | 3.7 |
| validation + insert | 1.5 | 3.6 | 3.9 | 2.1 | 1.9 |
| eager loading (20 posts) | 3.6 | 4.0 | 4.0 | 3.7 | 3.7 |
| rate limited route | 2.9 | 3.9 | 4.0 | 3.5 | 3.7 |
| token + rate limit + cache | 3.3 | 4.0 | 4.0 | 3.7 | 3.8 |
| login (bcrypt) | 4.0 | 4.0 | 4.0 | 4.0 | 4.0 |

## Throughput (PostgreSQL)

The scenarios that query, against one PostgreSQL server on the servers' cores, as a database on the same machine would be. Daravel keeps a pool of 4 connections per isolate; Octane one connection per worker; classic connects for every request. Laravel Go and Laravel Rust keep their default pool, 10 connections for the process at any worker count. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5 248 req/s (5 014–5 392), p99 13 ms | 986 req/s (983–989), p99 51 ms | – | 10 549 req/s (10 531–10 803), p99 14 ms | 21 920 req/s (21 160–22 269), p99 3.0 ms | 5.3× |
| validation + insert | 2 650 req/s (2 418–2 821), p99 22 ms | 573 req/s (560–609), p99 91 ms | – | 5 021 req/s (4 893–5 079), p99 35 ms | 7 227 req/s (6 993–7 639), p99 7.5 ms | 4.6× |
| eager loading (20 posts) | 509 req/s (494–530), p99 115 ms | 207 req/s (207–211), p99 235 ms | – | 1 636 req/s (1 615–1 660), p99 69 ms | 3 386 req/s (3 356–3 401), p99 15 ms | 2.5× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: |
| JSON + one query | 1.0 | 1.2 | – | 0.9 | 1.0 |
| validation + insert | 0.9 | 1.0 | – | 1.0 | 1.0 |
| eager loading (20 posts) | 1.3 | 1.0 | – | 1.0 | 1.0 |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13 605 req/s (13 410–13 713), p99 6.8 ms | 3 193 req/s (3 185–3 211), p99 18 ms | 491 req/s (486–492), p99 113 ms | 25 695 req/s (25 626–25 814), p99 6.2 ms | 37 659 req/s (37 405–38 554), p99 2.3 ms | 4.3× |
| validation + insert | 5 978 req/s (5 946–6 032), p99 14 ms | 2 055 req/s (2 046–2 065), p99 26 ms | 444 req/s (436–445), p99 123 ms | 8 349 req/s (8 127–8 361), p99 20 ms | 10 242 req/s (9 995–10 374), p99 6.1 ms | 2.9× |
| eager loading (20 posts) | 1 006 req/s (988–1 056), p99 78 ms | 804 req/s (802–809), p99 63 ms | 311 req/s (309–315), p99 173 ms | 3 843 req/s (3 817–3 869), p99 29 ms | 7 043 req/s (6 986–7 050), p99 8.8 ms | 1.3× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: |
| JSON + one query | 2.8 | 3.5 | 1.8 | 2.9 | 2.5 |
| validation + insert | 2.5 | 3.3 | 2.0 | 2.4 | 2.0 |
| eager loading (20 posts) | 3.0 | 3.6 | 2.4 | 3.0 | 2.8 |

## Overload, open loop (Daravel, SQLite)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### 1 worker, 512 connections, 12 042 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 8 884 req/s | 4580 ms | 0.0% | 150 924 |
| `HTTP_MAX_IN_FLIGHT` | 9 318 req/s | 4465 ms | 0.3% | 136 327 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 9 270 req/s | 5094 ms | 1.6% | 126 316 |

### 4 workers, 512 connections, 41 265 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 25 898 req/s | 5881 ms | 0.0% | 745 595 |
| `HTTP_MAX_IN_FLIGHT` | 25 936 req/s | 5849 ms | 0.0% | 741 924 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 25 754 req/s | 5976 ms | 0.0% | 748 450 |

## Overload, open loop (Daravel, PostgreSQL)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### 1 worker, 512 connections, 7 697 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 4 136 req/s | 6548 ms | 0.0% | 178 589 |
| `HTTP_MAX_IN_FLIGHT` | 2 870 req/s | 26 ms | 62.6% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 2 832 req/s | 31 ms | 63.0% | 0 |

### 4 workers, 512 connections, 20 382 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 10 247 req/s | 7048 ms | 0.0% | 503 979 |
| `HTTP_MAX_IN_FLIGHT` | 8 659 req/s | 3546 ms | 53.4% | 90 169 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 8 583 req/s | 3445 ms | 53.5% | 91 971 |

## Overload, closed loop (Daravel, SQLite)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 7 118 req/s | 238 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 7 464 req/s | 77 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 7 073 req/s | 1245 ms | 1.1% | 0 |

### 4 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 22 683 req/s | 36 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 22 704 req/s | 36 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 22 466 req/s | 37 ms | 0.0% | 0 |

## Overload, closed loop (Daravel, PostgreSQL)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 3 619 req/s | 188 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 1 339 req/s | 1476 ms | 66.7% | 49 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 1 663 req/s | 2050 ms | 66.6% | 94 |

### 4 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 8 534 req/s | 93 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 5 063 req/s | 1040 ms | 54.4% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 5 053 req/s | 1028 ms | 54.0% | 0 |

## Saturation curve

The same scenario at a growing number of keep-alive connections. Throughput that stops growing while p99 climbs is the saturation point; errors are responses ≥ 400 and failed connections. One run at each number of connections.

### GET /ping, 4 workers

| Connections | dart:io | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: | --: |
| 16 | 54 080 req/s, p99 1.4 ms | 34 829 req/s, p99 1.5 ms | 5 063 req/s, p99 6.4 ms | 2 120 req/s, p99 15 ms | 64 251 req/s, p99 1.2 ms | 149 588 req/s, p99 518 µs |
| 64 | 71 194 req/s, p99 3.0 ms | 44 599 req/s, p99 3.8 ms | 5 324 req/s, p99 15 ms | 2 168 req/s, p99 32 ms | 72 790 req/s, p99 3.3 ms | 176 379 req/s, p99 820 µs |
| 256 | 85 022 req/s, p99 7.0 ms | 51 846 req/s, p99 8.4 ms | 5 303 req/s, p99 52 ms | 2 162 req/s, p99 121 ms | 81 928 req/s, p99 18 ms | 197 174 req/s, p99 3.3 ms |
| 1024 | 86 647 req/s, p99 31 ms | 17 792 req/s, p99 40 ms | 5 307 req/s, p99 199 ms | 2 164 req/s, p99 479 ms | 82 604 req/s, p99 94 ms | 148 429 req/s, p99 20 ms |

### JSON + one query, 4 workers

| Connections | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: |
| 16 | 19 554 req/s, p99 3.7 ms | 3 772 req/s, p99 8.2 ms | 1 377 req/s, p99 21 ms | 27 468 req/s, p99 3.0 ms | 56 963 req/s, p99 923 µs |
| 64 | 27 841 req/s, p99 4.2 ms | 3 877 req/s, p99 17 ms | 1 371 req/s, p99 44 ms | 28 448 req/s, p99 11 ms | 60 494 req/s, p99 1.8 ms |
| 256 | 26 866 req/s, p99 12 ms | 3 839 req/s, p99 69 ms | 1 369 req/s, p99 187 ms | 32 775 req/s, p99 27 ms | 61 942 req/s, p99 8.1 ms |
| 1024 | 21 155 req/s, p99 73 ms | 3 878 req/s, p99 268 ms | 1 373 req/s, p99 746 ms | 31 484 req/s, p99 132 ms | 57 996 req/s, p99 43 ms |

## Cross-check with oha

The same servers measured by [oha](https://github.com/hatoo/oha), a load generator written in Rust, next to this harness's median. A ratio near 1.0 means the numbers above are not an artefact of the Dart load generator.

| Scenario | Server | Harness | oha | oha ÷ harness | p99 harness | p99 oha | Not 2xx |
| :-- | :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | Daravel, 4 workers, 64 connections | 47 914 req/s | 55 089 req/s | 1.15 | 3.9 ms | 1.9 ms | 0 |
| JSON + one query | Daravel, 4 workers, 64 connections | 27 425 req/s | 28 262 req/s | 1.031 | 4.3 ms | 3.4 ms | 0 |
| eager loading (20 posts) | Daravel, 4 workers, 64 connections | 3 887 req/s | 3 769 req/s | 0.97 | 25 ms | 30 ms | 0 |
| GET /ping | Laravel Go, 4 workers, 64 connections | 72 078 req/s | 80 753 req/s | 1.12 | 3.3 ms | 11 ms | 0 |
| JSON + one query | Laravel Go, 4 workers, 64 connections | 27 417 req/s | 27 664 req/s | 1.009 | 16 ms | 23 ms | 0 |
| eager loading (20 posts) | Laravel Go, 4 workers, 64 connections | 4 122 req/s | 4 249 req/s | 1.031 | 26 ms | 35 ms | 0 |
| GET /ping | Laravel Octane, 4 workers, 64 connections | 5 244 req/s | 5 294 req/s | 1.01 | 16 ms | 18 ms | 0 |
| JSON + one query | Laravel Octane, 4 workers, 64 connections | 3 894 req/s | 3 839 req/s | 0.986 | 17 ms | 21 ms | 0 |
| eager loading (20 posts) | Laravel Octane, 4 workers, 64 connections | 908 req/s | 891 req/s | 0.981 | 57 ms | 78 ms | 0 |
| GET /ping | Laravel Rust, 4 workers, 64 connections | 174 270 req/s | 175 459 req/s | 1.007 | 831 µs | 620 µs | 0 |
| JSON + one query | Laravel Rust, 4 workers, 64 connections | 62 004 req/s | 59 291 req/s | 0.956 | 1.8 ms | 2.2 ms | 0 |
| eager loading (20 posts) | Laravel Rust, 4 workers, 64 connections | 1 605 req/s | 1 618 req/s | 1.008 | 35 ms | 45 ms | 0 |
