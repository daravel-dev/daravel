# Daravel and Laravel under load

```text
date:        2026-12-30T17:11:41Z
commit:      230336218eeaba614d59c8b82dbcebcd80f2cd6d
daravel:     1.36.2
cpu:         Intel Core i7, 8 cores / 16 threads, a laptop; Linux in WSL2 (virtualised)
dart:        Dart SDK version: 3.14.5 (stable) (Tue Dec 22 00:00:35 2026 -0800) on "linux_x64" (dart@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef)
php:         8.4.28 (opcache.enable=1, opcache.jit=disable)
frankenphp:  FrankenPHP v1.14.1 PHP 8.4.28 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE=
laravel:     Laravel Framework 12.78.0
octane:      v2.28.0
laravel go:  v0.2.0 (golang:1.27.4-alpine3.23)
laravel rust: 0.2.0 (rust:1.99.1-slim-trixie)
postgres:    postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1) (postgres@sha256:00bac32e99d4924150fa2a55aa5ae7ef0cea493b04f9484af55219ca20152a57)
oha:         oha 1.16.0 (oha-linux-amd64, sha256 620bb9e16fb53eab…)
settings:    RUNS=5 DURATION=6s WORKERS=2 CURVE=16,64,256,1024 CURVE_SCENARIOS=1,2 PG_SCENARIOS=2,3,4,11,12 OVERLOAD_CONNECTIONS=512 MAX_IN_FLIGHT=32 MAX_QUEUE_DELAY=50ms NOFILE=65536:524288 ENGINES=io,native BEFORE=v1.27.15
cpus:        servers 12,14, load generators 0-11
```

## Throughput (SQLite)

Every server reads one SQLite file on the same disk. Laravel Go and Laravel Rust are betas, at the versions the environment above names; neither has a package like Sanctum, so the token check of their token scenario is code of the benchmark application. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. The ratio is that of Daravel on dart:io, its default engine. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 27 302 req/s (26 834–28 055), p99 4.1 ms | 9 174 req/s (9 041–9 634), p99 8.6 ms | 6 200 req/s (6 103–6 434), p99 12 ms | 809 req/s (800–858), p99 89 ms | – | 10 563 req/s (10 071–10 661), p99 11 ms | 17 479 req/s (17 322–18 139), p99 4.7 ms | 11.3× |
| JSON + one query | 14 135 req/s (13 562–14 377), p99 6.3 ms | 5 960 req/s (5 600–6 098), p99 13 ms | 4 375 req/s (4 118–4 454), p99 18 ms | 619 req/s (570–663), p99 110 ms | – | 4 472 req/s (4 233–4 565), p99 19 ms | 7 469 req/s (7 338–7 911), p99 9.9 ms | 9.6× |
| validation + insert | 6 476 req/s (6 254–6 547), p99 22 ms | 3 360 req/s (3 262–3 543), p99 31 ms | 2 844 req/s (1 496–2 963), p99 35 ms | 452 req/s (443–482), p99 157 ms | – | 2 519 req/s (2 429–2 556), p99 719 ms | 2 280 req/s (2 259–2 339), p99 83 ms | 7.4× |
| eager loading (20 posts) | 1 502 req/s (1 460–1 541), p99 54 ms | 1 249 req/s (1 150–1 274), p99 58 ms | 744 req/s (718–752), p99 100 ms | 147 req/s (136–150), p99 456 ms | – | 768 req/s (724–792), p99 2352 ms | 1 451 req/s (1 358–1 496), p99 52 ms | 8.5× |
| rate limited route | 24 243 req/s (22 837–24 467), p99 4.4 ms | 7 890 req/s (7 503–8 001), p99 9.9 ms | 5 903 req/s (5 798–6 012), p99 13 ms | 668 req/s (624–695), p99 109 ms | – | 8 470 req/s (8 227–8 560), p99 12 ms | 12 551 req/s (11 872–12 801), p99 6.2 ms | 11.8× |
| token + rate limit + cache | 8 247 req/s (7 925–8 395), p99 10 ms | 3 918 req/s (3 619–4 049), p99 20 ms | – | 434 req/s (357–439), p99 172 ms | – | 2 930 req/s (2 901–3 074), p99 475 ms | 4 458 req/s (4 290–4 552), p99 18 ms | 9.0× |
| login (bcrypt) | 35 req/s (34–36), p99 1903 ms | 36 req/s (35–36), p99 1880 ms | 36 req/s (35–37), p99 1947 ms | 19 req/s (18–20), p99 3510 ms | – | 17 req/s (17–18), p99 4712 ms | 31 req/s (30–32), p99 2498 ms | 1.9× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 1.0 | 1.1 | 1.1 | 1.2 | – | 1.0 | 1.0 |
| JSON + one query | 1.0 | 1.1 | 1.1 | 1.2 | – | 1.0 | 1.3 |
| validation + insert | 0.9 | 1.0 | 1.0 | 1.1 | – | 0.9 | 1.3 |
| eager loading (20 posts) | 1.0 | 1.0 | 1.0 | 1.1 | – | 1.0 | 1.6 |
| rate limited route | 1.0 | 1.1 | 1.1 | 1.2 | – | 1.0 | 1.0 |
| token + rate limit + cache | 1.0 | 1.1 | – | 1.1 | – | 1.0 | 1.3 |
| login (bcrypt) | 1.9 | 1.9 | 2.0 | 1.0 | – | 1.0 | 2.0 |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 29 886 req/s (28 246–30 378), p99 5.0 ms | 13 895 req/s (13 184–14 377), p99 7.2 ms | 8 931 req/s (8 519–9 168), p99 10 ms | 1 268 req/s (1 227–1 298), p99 65 ms | 582 req/s (558–600), p99 131 ms | 14 925 req/s (14 455–15 068), p99 25 ms | 23 687 req/s (20 684–23 845), p99 4.5 ms | 11.0× |
| JSON + one query | 17 799 req/s (17 302–18 017), p99 5.9 ms | 9 253 req/s (9 093–9 355), p99 11 ms | 6 626 req/s (6 439–6 794), p99 12 ms | 994 req/s (947–1 007), p99 74 ms | 388 req/s (371–393), p99 207 ms | 7 138 req/s (6 861–7 276), p99 57 ms | 12 107 req/s (10 373–12 379), p99 9.7 ms | 9.3× |
| validation + insert | 4 624 req/s (4 452–5 005), p99 30 ms | 3 068 req/s (2 920–3 086), p99 31 ms | 2 611 req/s (2 546–2 706), p99 37 ms | 716 req/s (673–719), p99 114 ms | 295 req/s (282–300), p99 245 ms | 2 653 req/s (2 523–2 742), p99 84 ms | 2 636 req/s (2 602–2 731), p99 77 ms | 4.3× |
| eager loading (20 posts) | 2 395 req/s (2 204–2 479), p99 39 ms | 2 045 req/s (1 971–2 089), p99 42 ms | 1 134 req/s (1 103–1 151), p99 67 ms | 225 req/s (219–233), p99 353 ms | 162 req/s (153–162), p99 507 ms | 1 226 req/s (1 184–1 235), p99 140 ms | 1 496 req/s (1 439–1 527), p99 57 ms | 9.1× |
| rate limited route | 24 710 req/s (23 395–25 323), p99 6.5 ms | 13 924 req/s (13 366–14 083), p99 9.2 ms | 9 885 req/s (9 349–9 933), p99 11 ms | 1 016 req/s (942–1 033), p99 81 ms | 516 req/s (492–526), p99 169 ms | 12 341 req/s (12 248–12 577), p99 32 ms | 17 393 req/s (16 955–18 396), p99 8.7 ms | 13.7× |
| token + rate limit + cache | 9 828 req/s (9 518–9 922), p99 12 ms | 6 462 req/s (6 249–6 571), p99 16 ms | – | 664 req/s (624–672), p99 113 ms | 308 req/s (283–314), p99 241 ms | 4 729 req/s (4 537–4 749), p99 100 ms | 7 732 req/s (7 499–7 860), p99 16 ms | 9.7× |
| login (bcrypt) | 36 req/s (35–37), p99 2034 ms | 36 req/s (35–36), p99 2337 ms | 36 req/s (35–36), p99 2644 ms | 35 req/s (34–36), p99 1887 ms | 34 req/s (32–34), p99 1992 ms | 32 req/s (31–33), p99 2854 ms | 31 req/s (31–32), p99 2397 ms | 1.0× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 1.6 | 2.0 | 1.9 | 1.9 | 2.0 | 1.9 | 1.9 |
| JSON + one query | 1.9 | 2.0 | 1.9 | 2.0 | 2.0 | 2.0 | 2.0 |
| validation + insert | 0.9 | 1.1 | 1.1 | 1.9 | 1.8 | 1.4 | 1.4 |
| eager loading (20 posts) | 1.9 | 2.0 | 1.9 | 2.0 | 2.0 | 1.9 | 2.0 |
| rate limited route | 1.8 | 1.9 | 1.9 | 2.0 | 2.0 | 1.9 | 2.0 |
| token + rate limit + cache | 1.9 | 1.9 | – | 2.0 | 2.0 | 2.0 | 2.0 |
| login (bcrypt) | 2.0 | 2.0 | 2.0 | 2.0 | 2.0 | 2.0 | 2.0 |

## Throughput (PostgreSQL)

The scenarios that query, against one PostgreSQL server on the servers' cores, as a database on the same machine would be. Daravel keeps a pool of 4 connections per isolate; Octane one connection per worker; classic connects for every request. Laravel Go and Laravel Rust keep their default pool, 10 connections for the process at any worker count. Median of 5 runs, lowest–highest in brackets; p99 is the median of the runs' p99. Errors, where there are any, are of all the runs together. The ratio is that of Daravel on dart:io, its default engine. Laravel classic boots the application for every request, as php-fpm does, and runs with the larger worker count only.

### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 10 415 req/s (9 960–10 463), p99 10 ms | 4 425 req/s (4 353–4 476), p99 18 ms | 2 589 req/s (2 559–2 633), p99 31 ms | 364 req/s (357–368), p99 199 ms | – | 4 920 req/s (4 794–5 092), p99 49 ms | 6 890 req/s (6 346–7 219), p99 12 ms | 12.2× |
| validation + insert | 1 329 req/s (1 250–1 356), p99 56 ms | 1 303 req/s (1 274–1 325), p99 60 ms | 813 req/s (805–822), p99 89 ms | 192 req/s (189–196), p99 349 ms | – | 1 834 req/s (1 801–1 852), p99 136 ms | 2 320 req/s (2 270–2 334), p99 32 ms | 6.8× |
| eager loading (20 posts) | 1 334 req/s (1 325–1 378), p99 62 ms | 895 req/s (863–906), p99 81 ms | 343 req/s (340–347), p99 202 ms | 92 req/s (91–93), p99 716 ms | – | 770 req/s (594–780), p99 209 ms | 1 300 req/s (792–1 393), p99 59 ms | 9.7× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 0.7 | 1.0 | 1.0 | 0.7 | – | 1.0 | 1.0 |
| validation + insert | 0.5 | 0.6 | 0.7 | 0.6 | – | 0.9 | 0.7 |
| eager loading (20 posts) | 0.9 | 1.0 | 1.1 | 0.7 | – | 1.0 | 1.0 |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9 707 req/s (9 444–9 943), p99 13 ms | 5 047 req/s (4 987–5 251), p99 19 ms | 3 228 req/s (3 149–3 290), p99 28 ms | 593 req/s (565–613), p99 130 ms | 163 req/s (159–164), p99 446 ms | 5 734 req/s (5 671–5 777), p99 41 ms | 7 394 req/s (7 164–7 447), p99 11 ms | 8.5× |
| validation + insert | 2 268 req/s (2 231–2 281), p99 34 ms | 2 115 req/s (1 693–2 130), p99 38 ms | 1 194 req/s (1 182–1 207), p99 65 ms | 336 req/s (325–339), p99 210 ms | 141 req/s (137–142), p99 477 ms | 1 943 req/s (1 870–1 968), p99 128 ms | 2 294 req/s (2 285–2 303), p99 32 ms | 6.3× |
| eager loading (20 posts) | 1 374 req/s (1 337–1 456), p99 74 ms | 1 052 req/s (888–1 071), p99 91 ms | 449 req/s (444–453), p99 171 ms | 155 req/s (150–160), p99 447 ms | 94 req/s (93–95), p99 700 ms | 957 req/s (955–974), p99 164 ms | 1 481 req/s (1 454–1 574), p99 51 ms | 6.8× |

Cores each server kept busy in those runs (its CPU time over the time of the load, median of the runs). A server can use more cores than it has workers: work on threads outside them (password hashing, a database driver's threads) counts too.

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 0.8 | 1.3 | 1.4 | 1.3 | 1.0 | 1.4 | 1.3 |
| validation + insert | 0.7 | 0.9 | 1.1 | 1.1 | 1.0 | 1.1 | 0.9 |
| eager loading (20 posts) | 1.1 | 1.3 | 1.5 | 1.4 | 1.3 | 1.5 | 1.3 |

## Overload, open loop (Daravel, SQLite)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections, 17 829 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 11 007 req/s | 4579 ms | 0.0% | 227 235 |
| `HTTP_MAX_IN_FLIGHT` | 2 714 req/s | 70 ms | 85.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 2 384 req/s | 68 ms | 85.9% | 0 |

### Daravel, dart:io, 1 worker, 512 connections, 8 193 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 5 703 req/s | 3777 ms | 0.0% | 76 595 |
| `HTTP_MAX_IN_FLIGHT` | 6 052 req/s | 3449 ms | 0.0% | 61 035 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 3 072 req/s | 529 ms | 59.9% | 0 |

### Daravel, native engine, 2 workers, 512 connections, 22 896 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 18 470 req/s | 3195 ms | 0.0% | 130 794 |
| `HTTP_MAX_IN_FLIGHT` | 6 036 req/s | 226 ms | 73.9% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 5 925 req/s | 223 ms | 73.7% | 0 |

### Daravel, dart:io, 2 workers, 512 connections, 12 389 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 7 629 req/s | 4278 ms | 0.0% | 143 719 |
| `HTTP_MAX_IN_FLIGHT` | 7 652 req/s | 4267 ms | 0.0% | 143 923 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 6 422 req/s | 2652 ms | 41.3% | 46 572 |

## Overload, open loop (Daravel, PostgreSQL)

Scenario 2's endpoint at a fixed arrival rate above its capacity, as from many independent users: the capacity is measured first, then a multiple of it is offered to each server, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). A refused request is not retried. Latency is counted from when each request was due, so waiting for a connection or behind a slow server counts. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections, 15 297 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 8 906 req/s | 4531 ms | 0.0% | 191 820 |
| `HTTP_MAX_IN_FLIGHT` | 4 073 req/s | 27 ms | 74.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 4 162 req/s | 22 ms | 73.3% | 0 |

### Daravel, dart:io, 1 worker, 512 connections, 6 575 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 4 235 req/s | 4115 ms | 0.0% | 68 755 |
| `HTTP_MAX_IN_FLIGHT` | 3 247 req/s | 19 ms | 49.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 3 480 req/s | 16 ms | 47.4% | 0 |

### Daravel, native engine, 2 workers, 512 connections, 14 354 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 9 909 req/s | 3937 ms | 0.0% | 134 836 |
| `HTTP_MAX_IN_FLIGHT` | 4 358 req/s | 63 ms | 70.2% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 3 921 req/s | 60 ms | 71.7% | 0 |

### Daravel, dart:io, 2 workers, 512 connections, 7 533 req/s offered

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 4 992 req/s | 3927 ms | 0.0% | 73 102 |
| `HTTP_MAX_IN_FLIGHT` | 3 867 req/s | 33 ms | 48.2% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 3 621 req/s | 34 ms | 50.0% | 0 |

## Overload, closed loop (Daravel, SQLite)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 13 450 req/s | 63 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 2 814 req/s | 36 ms | 89.8% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 2 690 req/s | 39 ms | 90.2% | 0 |

### Daravel, dart:io, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 5 099 req/s | 271 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 4 877 req/s | 315 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 3 276 req/s | 113 ms | 54.2% | 0 |

### Daravel, native engine, 2 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 19 013 req/s | 41 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 7 043 req/s | 31 ms | 76.2% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 6 856 req/s | 34 ms | 76.3% | 0 |

### Daravel, dart:io, 2 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 7 226 req/s | 95 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 7 153 req/s | 92 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 6 348 req/s | 84 ms | 27.5% | 0 |

## Overload, closed loop (Daravel, PostgreSQL)

Scenario 2's endpoint flooded with far more keep-alive connections than the workers can serve, without a limit and with [load shedding](https://github.com/daravel-dev/daravel/blob/main/docs/guide/deployment.md#load-shedding). Each client sends its next request as soon as one is answered, refused ones included, so the number waiting never falls: the worst case for shedding, which can only add the cost of its refusals here. Goodput counts successful responses only, p99 is of those. Goodput and p99 are the median of 5 runs; refused and errors are of all 5 runs together. Refused is the share of the requests answered with a success or a `503`: errors are not counted in it.

### Daravel, native engine, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 8 797 req/s | 73 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 253 req/s | 178 ms | 99.2% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 157 req/s | 195 ms | 99.5% | 0 |

### Daravel, dart:io, 1 worker, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 3 714 req/s | 177 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 159 req/s | 261 ms | 99.1% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 118 req/s | 263 ms | 99.3% | 0 |

### Daravel, native engine, 2 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 9 633 req/s | 72 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 706 req/s | 152 ms | 98.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 509 req/s | 148 ms | 98.6% | 0 |

### Daravel, dart:io, 2 workers, 512 connections

| Limit | Goodput | p99 | Refused (503) | Errors |
| :-- | --: | --: | --: | --: |
| no limit | 3 965 req/s | 176 ms | 0.0% | 0 |
| `HTTP_MAX_IN_FLIGHT` | 409 req/s | 220 ms | 98.1% | 0 |
| `HTTP_MAX_IN_FLIGHT` + `HTTP_MAX_QUEUE_DELAY` | 282 req/s | 233 ms | 98.7% | 0 |

## Saturation curve

The same scenario at a growing number of keep-alive connections. Throughput that stops growing while p99 climbs is the saturation point; errors are responses ≥ 400 and failed connections. One run at each number of connections.

### GET /ping, 2 workers

| Connections | dart:io | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: | --: | --: | --: |
| 16 | 9 995 req/s, p99 2.9 ms | 16 062 req/s, p99 1.6 ms | 12 484 req/s, p99 2.9 ms | 8 488 req/s, p99 3.7 ms | 1 314 req/s, p99 20 ms | 591 req/s, p99 46 ms | 12 416 req/s, p99 5.4 ms | 16 503 req/s, p99 1.5 ms |
| 64 | 12 375 req/s, p99 8.5 ms | 29 842 req/s, p99 4.9 ms | 13 791 req/s, p99 7.8 ms | 9 443 req/s, p99 9.3 ms | 1 303 req/s, p99 58 ms | 602 req/s, p99 126 ms | 14 568 req/s, p99 27 ms | 24 406 req/s, p99 4.4 ms |
| 256 | 12 808 req/s, p99 29 ms | 37 749 req/s, p99 15 ms | 13 377 req/s, p99 27 ms | 9 197 req/s, p99 35 ms | 1 281 req/s, p99 225 ms | 597 req/s, p99 485 ms | 14 870 req/s, p99 170 ms | 24 141 req/s, p99 18 ms |
| 1024 | 11 593 req/s, p99 115 ms | 39 863 req/s, p99 45 ms | 10 089 req/s, p99 332 ms | 7 533 req/s, p99 335 ms | 1 272 req/s, p99 861 ms | 594 req/s, p99 1747 ms | 14 223 req/s, p99 1910 ms | 20 044 req/s, p99 93 ms |

### JSON + one query, 2 workers

| Connections | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust |
| --: | --: | --: | --: | --: | --: | --: | --: |
| 16 | 12 847 req/s, p99 2.4 ms | 6 161 req/s, p99 3.4 ms | 6 733 req/s, p99 3.4 ms | 1 038 req/s, p99 23 ms | 381 req/s, p99 67 ms | 7 312 req/s, p99 11 ms | 11 953 req/s, p99 2.7 ms |
| 64 | 18 080 req/s, p99 6.1 ms | 9 348 req/s, p99 9.2 ms | 6 817 req/s, p99 12 ms | 938 req/s, p99 90 ms | 405 req/s, p99 182 ms | 7 160 req/s, p99 31 ms | 12 122 req/s, p99 9.6 ms |
| 256 | 20 019 req/s, p99 20 ms | 8 980 req/s, p99 39 ms | 6 218 req/s, p99 59 ms | 989 req/s, p99 274 ms | 399 req/s, p99 732 ms | 7 000 req/s, p99 459 ms | 12 077 req/s, p99 34 ms |
| 1024 | 18 250 req/s, p99 89 ms | 7 022 req/s, p99 778 ms | 3 592 req/s, p99 4376 ms | 968 req/s, p99 1147 ms | 394 req/s, p99 2649 ms | 6 534 req/s, p99 659 ms | 9 781 req/s, p99 134 ms |

## Cross-check with oha

The same servers measured by [oha](https://github.com/hatoo/oha), a load generator written in Rust, next to this harness's median. A ratio near 1.0 means the numbers above are not an artefact of the Dart load generator.

| Scenario | Server | Harness | oha | oha ÷ harness | p99 harness | p99 oha | Not 2xx |
| :-- | :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | Daravel, native engine, 2 workers, 64 connections | 29 886 req/s | 35 328 req/s | 1.182 | 5.0 ms | 3.9 ms | 0 |
| JSON + one query | Daravel, native engine, 2 workers, 64 connections | 17 799 req/s | 20 384 req/s | 1.145 | 5.9 ms | 4.9 ms | 0 |
| eager loading (20 posts) | Daravel, native engine, 2 workers, 64 connections | 2 395 req/s | 2 507 req/s | 1.047 | 39 ms | 39 ms | 0 |
| GET /ping | Daravel, dart:io, 2 workers, 64 connections | 13 895 req/s | 14 532 req/s | 1.046 | 7.2 ms | 7.3 ms | 0 |
| JSON + one query | Daravel, dart:io, 2 workers, 64 connections | 9 253 req/s | 10 194 req/s | 1.102 | 11 ms | 10 ms | 0 |
| eager loading (20 posts) | Daravel, dart:io, 2 workers, 64 connections | 2 045 req/s | 2 191 req/s | 1.071 | 42 ms | 41 ms | 0 |
| GET /ping | Laravel Go, 2 workers, 64 connections | 14 925 req/s | 15 888 req/s | 1.065 | 25 ms | 28 ms | 0 |
| JSON + one query | Laravel Go, 2 workers, 64 connections | 7 138 req/s | 7 844 req/s | 1.099 | 57 ms | 50 ms | 0 |
| eager loading (20 posts) | Laravel Go, 2 workers, 64 connections | 1 226 req/s | 1 324 req/s | 1.08 | 140 ms | 135 ms | 0 |
| GET /ping | Laravel Octane, 2 workers, 64 connections | 1 268 req/s | 1 391 req/s | 1.097 | 65 ms | 55 ms | 0 |
| JSON + one query | Laravel Octane, 2 workers, 64 connections | 994 req/s | 1 081 req/s | 1.088 | 74 ms | 69 ms | 0 |
| eager loading (20 posts) | Laravel Octane, 2 workers, 64 connections | 225 req/s | 251 req/s | 1.116 | 353 ms | 297 ms | 0 |
| GET /ping | Laravel Rust, 2 workers, 64 connections | 23 687 req/s | 24 667 req/s | 1.041 | 4.5 ms | 4.1 ms | 0 |
| JSON + one query | Laravel Rust, 2 workers, 64 connections | 12 107 req/s | 13 216 req/s | 1.092 | 9.7 ms | 8.6 ms | 0 |
| eager loading (20 posts) | Laravel Rust, 2 workers, 64 connections | 1 496 req/s | 1 605 req/s | 1.073 | 57 ms | 53 ms | 0 |

## Noise

The same build of Daravel on dart:io, measured first and last in every run, with every other server between: how much more or less the second measurement gave. What two servers differ by less than this says nothing.

| Scenario | Median | Lowest to highest |
| :-- | --: | --: |
| GET /ping, 2 workers | +6.3% | −0.7% to +8.3% |
| JSON + one query, 2 workers | +2.3% | +1.1% to +2.5% |
