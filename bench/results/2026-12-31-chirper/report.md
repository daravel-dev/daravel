# Laravel's Chirper benchmark, 2026-12-31

Measured by https://github.com/daravel-dev/daravel/actions/runs/52888195245 at 1c1a5868b6119dbd76e3af99a9dbaa1db59e392c, each round on a virtual machine of its own with neighbours: compare the apps with each other, not the numbers of two runs of this workflow. How it is run is in bench/README.md.

### Ramp: best full 10 s window without HTTP failures

Median of the runs [lowest–highest]. RPS: successful requests per second; p50/p95/p99 in ms; RAM: the app's highest memory in MiB during the run.

| App | RPS | p50 | p95 | p99 | RAM |
| --- | --: | --: | --: | --: | --: |
| Daravel 1.36.2 | 1991 [1983–1991] | 1 [1–27] | 5 [3–63] | 11 [8–81] | 51 [51–52] |
| Daravel 1.36.2, native engine | 1992 [1992–1993] | 1 [1–21] | 4 [3–56] | 10 [8–74] | 30 [29–71] |
| Laravel Go | 1991 [1703–1992] | 1 [1–64] | 7 [5–121] | 14 [10–187] | 11 [11–151] |
| Laravel PHP | 188 [108–195] | 760 [306–1770] | 1428 [658–2191] | 1512 [693–2236] | 228 [227–230] |
| Laravel Rust | 1991 [1808–1991] | 1 [1–34] | 5 [4–105] | 15 [13–160] | 11 [11–171] |

### Steady 50 RPS: busiest full 10 s window

Median of the runs [lowest–highest]. p50/p95/p99 in ms; CPU: the app's highest CPU in % of its one core; RAM: its highest memory in MiB during the run.

| App | p50 | p95 | p99 | CPU | RAM |
| --- | --: | --: | --: | --: | --: |
| Daravel 1.36.2 | 1 [1–2] | 1 [1–2] | 2 [1–3] | 1.5 [1.4–3.9] | 19 [19–20] |
| Daravel 1.36.2, native engine | 1 [1–2] | 1 [1–2] | 2 [1–3] | 1.3 [1.2–3.2] | 18 [18–18] |
| Laravel Go | 1 [1–2] | 2 [2–3] | 3 [2–4] | 2.6 [2.0–4.0] | 9 [9–9] |
| Laravel PHP | 7 [7–12] | 21 [20–34] | 22 [21–35] | 35.6 [31.5–48.5] | 97 [94–99] |
| Laravel Rust | 1 [1–2] | 1 [1–3] | 2 [2–3] | 1.8 [1.5–3.2] | 8 [8–8] |

### CPU in the window that counts

Median of the runs [lowest–highest], in % of one core. The app has a core that nothing else uses; which cores MySQL, the proxy and k6 have, and whether they share them, is in environment.txt. Where one of the three, or all of them on shared cores, is at the end of what it has and the app is not, the number above is theirs and the app can do more.

| Profile | App | App | MySQL | Proxy | k6 |
| --- | --- | --: | --: | --: | --: |
| ramp | Daravel 1.36.2 | 28 [28–67] | 30 [29–66] | 36 [36–60] | 130 [128–168] |
| ramp | Daravel 1.36.2, native engine | 21 [20–48] | 31 [29–65] | 37 [35–60] | 133 [130–172] |
| ramp | Laravel Go | 59 [57–92] | 38 [38–90] | 36 [35–58] | 134 [127–142] |
| ramp | Laravel PHP | 100 [100–100] | 5 [5–10] | 5 [5–8] | 14 [14–17] |
| ramp | Laravel Rust | 38 [37–82] | 28 [27–69] | 37 [36–61] | 132 [131–160] |
| steady | Daravel 1.36.2 | 1 [1–3] | 1 [1–3] | 1 [1–3] | 4 [4–7] |
| steady | Daravel 1.36.2, native engine | 1 [1–3] | 1 [1–3] | 1 [1–3] | 4 [4–6] |
| steady | Laravel Go | 2 [2–4] | 1 [1–3] | 1 [1–3] | 4 [4–6] |
| steady | Laravel PHP | 28 [27–45] | 1 [1–4] | 1 [1–3] | 4 [4–7] |
| steady | Laravel Rust | 1 [1–3] | 1 [1–2] | 1 [1–3] | 4 [4–6] |

### Every run

| Profile | App | Round | Window start | RPS | Dropped (window) | Failed checks (window) | p50 | p95 | p99 | CPU % | mean CPU % | RAM MiB | RSS MiB | MySQL CPU % | k6 CPU % | HTTP failures (run) | Dropped (run) | Failed checks (run) |
| --- | --- | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: | --: |
| ramp | Daravel 1.36.2 | 1 | 1190 s | 1991.4 | 0 | 0 | 0.7 | 4.5 | 10.8 | 30.4 | 14.8 | 51 | 50 | 32.0 | 137.9 | 0 | 0 | 0 |
| ramp | Daravel 1.36.2, native engine | 1 | 1190 s | 1991.5 | 0 | 0 | 0.7 | 4.1 | 9.5 | 23.1 | 10.8 | 29 | 28 | 33.7 | 138.2 | 0 | 0 | 0 |
| ramp | Laravel Go | 1 | 1190 s | 1991.4 | 0 | 0 | 1.3 | 6.7 | 14.1 | 60.3 | 30.0 | 11 | 9 | 38.2 | 137.1 | 0 | 0 | 0 |
| ramp | Laravel PHP | 1 | 130 s | 187.8 | 189 | 0 | 1769.8 | 2190.8 | 2235.6 | 100.5 | 95.5 | 227 | 196 | 7.1 | 55.5 | 306310 | 868895 | 612620 |
| ramp | Laravel Rust | 1 | 1190 s | 1991.4 | 0 | 0 | 0.8 | 5.1 | 13.2 | 37.6 | 19.0 | 11 | 10 | 27.4 | 138.8 | 0 | 0 | 0 |
| steady | Daravel 1.36.2 | 1 | 10 s | 50.0 | 0 | 0 | 0.8 | 1.3 | 1.8 | 1.5 | 1.1 | 19 | 18 | 1.8 | 8.9 | 0 | 0 | 0 |
| steady | Daravel 1.36.2, native engine | 1 | 10 s | 50.0 | 0 | 0 | 0.8 | 1.3 | 1.5 | 1.3 | 0.9 | 18 | 17 | 1.8 | 9.6 | 0 | 0 | 0 |
| steady | Laravel Go | 1 | 10 s | 50.0 | 0 | 0 | 1.0 | 1.9 | 2.5 | 2.0 | 1.7 | 9 | 8 | 2.0 | 8.6 | 0 | 0 | 0 |
| steady | Laravel PHP | 1 | 10 s | 50.0 | 0 | 0 | 7.3 | 21.2 | 22.2 | 35.6 | 27.8 | 94 | 69 | 2.3 | 10.9 | 0 | 0 | 0 |
| steady | Laravel Rust | 1 | 10 s | 50.0 | 0 | 0 | 0.8 | 1.5 | 1.7 | 1.5 | 1.2 | 8 | 7 | 1.5 | 7.5 | 0 | 0 | 0 |
| ramp | Daravel 1.36.2 | 2 | 1190 s | 1991.3 | 0 | 0 | 0.7 | 3.2 | 8.2 | 42.0 | 14.7 | 51 | 50 | 38.7 | 153.8 | 0 | 0 | 0 |
| ramp | Daravel 1.36.2, native engine | 2 | 1190 s | 1991.6 | 0 | 0 | 0.6 | 3.0 | 8.2 | 25.8 | 10.8 | 30 | 28 | 35.5 | 151.6 | 0 | 0 | 0 |
| ramp | Laravel Go | 2 | 1190 s | 1991.7 | 0 | 0 | 1.1 | 4.9 | 10.0 | 61.4 | 28.7 | 11 | 9 | 41.3 | 152.7 | 0 | 0 | 0 |
| ramp | Laravel PHP | 2 | 120 s | 195.3 | 0 | 0 | 305.9 | 657.8 | 692.6 | 100.2 | 95.2 | 230 | 199 | 9.0 | 57.4 | 304396 | 868887 | 608792 |
| ramp | Laravel Rust | 2 | 1190 s | 1991.4 | 0 | 0 | 0.8 | 4.4 | 14.9 | 37.9 | 19.1 | 11 | 9 | 27.8 | 137.3 | 0 | 0 | 0 |
| steady | Daravel 1.36.2 | 2 | 10 s | 50.0 | 0 | 0 | 0.7 | 1.1 | 1.3 | 1.4 | 1.0 | 20 | 18 | 1.5 | 7.5 | 0 | 0 | 0 |
| steady | Daravel 1.36.2, native engine | 2 | 10 s | 50.0 | 0 | 0 | 0.6 | 1.1 | 1.4 | 1.2 | 0.8 | 18 | 17 | 1.9 | 13.2 | 0 | 0 | 0 |
| steady | Laravel Go | 2 | 10 s | 50.0 | 0 | 0 | 0.9 | 1.6 | 2.0 | 2.6 | 1.6 | 9 | 8 | 2.4 | 7.5 | 0 | 0 | 0 |
| steady | Laravel PHP | 2 | 10 s | 50.0 | 0 | 0 | 7.1 | 20.5 | 21.1 | 31.5 | 26.7 | 97 | 69 | 1.9 | 9.0 | 0 | 0 | 0 |
| steady | Laravel Rust | 2 | 10 s | 50.0 | 0 | 0 | 0.8 | 1.3 | 1.6 | 1.8 | 1.1 | 8 | 7 | 1.6 | 7.8 | 0 | 0 | 0 |
| ramp | Daravel 1.36.2 | 3 | 1190 s | 1983.3 | 6 | 0 | 27.5 | 62.5 | 81.4 | 68.5 | 39.0 | 52 | 50 | 69.0 | 175.1 | 0 | 17 | 0 |
| ramp | Daravel 1.36.2, native engine | 3 | 1190 s | 1992.6 | 0 | 0 | 21.0 | 55.9 | 73.8 | 54.0 | 29.9 | 71 | 69 | 71.0 | 181.2 | 0 | 137 | 0 |
| ramp | Laravel Go | 3 | 1020 s | 1703.3 | 18 | 0 | 63.8 | 120.9 | 186.9 | 99.3 | 50.9 | 151 | 146 | 95.6 | 151.9 | 861 | 161094 | 1722 |
| ramp | Laravel PHP | 3 | 70 s | 108.1 | 4 | 0 | 759.5 | 1428.1 | 1512.1 | 101.1 | 97.3 | 228 | 197 | 10.9 | 71.6 | 323104 | 868922 | 646208 |
| ramp | Laravel Rust | 3 | 1070 s | 1808.2 | 0 | 0 | 34.0 | 105.1 | 160.4 | 100.2 | 45.8 | 171 | 165 | 77.0 | 169.5 | 1678 | 97313 | 3356 |
| steady | Daravel 1.36.2 | 3 | 10 s | 50.0 | 0 | 0 | 2.0 | 2.4 | 2.7 | 3.9 | 3.1 | 19 | 17 | 3.5 | 12.1 | 0 | 0 | 0 |
| steady | Daravel 1.36.2, native engine | 3 | 10 s | 50.0 | 0 | 0 | 1.8 | 2.2 | 2.6 | 3.2 | 2.5 | 18 | 17 | 3.6 | 12.3 | 0 | 0 | 0 |
| steady | Laravel Go | 3 | 10 s | 50.0 | 0 | 0 | 2.2 | 3.4 | 4.1 | 4.0 | 3.6 | 9 | 8 | 3.9 | 10.9 | 0 | 0 | 0 |
| steady | Laravel PHP | 3 | 10 s | 50.0 | 0 | 0 | 12.1 | 34.3 | 35.4 | 48.5 | 44.2 | 99 | 74 | 4.6 | 11.5 | 0 | 0 | 0 |
| steady | Laravel Rust | 3 | 10 s | 50.0 | 0 | 0 | 1.9 | 2.6 | 2.9 | 3.2 | 2.9 | 8 | 7 | 3.1 | 11.2 | 0 | 0 | 0 |

### Environment

```text
== round 1
date:          2026-12-31T04:52:27Z
commit:        1c1a5868b6119dbd76e3af99a9dbaa1db59e392c
machine:       aarch64 Linux 7.0.0-1020-azure, Neoverse-V3, 4 cores, 4 threads, 15 GiB, virtualised: microsoft
docker:        28.0.4, pinned cores
upstream:      laravel/laravel-framework-benchmarking-2026@820bd6cde24f4b7cd7d0956874f724309ea0cb3e (files checked by bench/chirper-run/upstream.sha256)
daravel:       daravel 1.36.2, daravel_mysql 1.36.2, daravel_native 1.36.2, dartisan_cli 1.36.2, mysql_dart vendored in daravel_mysql (pub.dev, bench/chirper/pubspec.lock)
dart:          AOT (dart:3.14.5@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef, on debian:bookworm-20261218-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c)
laravel php:   Laravel Framework 13.42.0, octane v2.24.0
php:           PHP 8.5.13 (cli) (built: Nov 24 2026 04:23:11) (ZTS)
frankenphp:    FrankenPHP v1.14.1 PHP 8.5.13 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (dunglas/frankenphp:1.14.1-php8.5-trixie@sha256:94e4b93b374810913d093166f516a04622bb93129808e6fa7ebbe1f20a2e6a7b)
laravel go:    go.laravel.com v0.1.1 (golang:1.27.4-alpine3.23@sha256:f70850ef6ce341e8b6427f677049145d63c0b7ce002d4d7e3d464828b1b96dcd, on alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2)
laravel rust:  laravel-rust 0.1.0 (rust:1.99.1-slim-trixie@sha256:f6c4a35d21dbb3c89d7a8d056c193e94fc09037f2b58dd858b09c39a47dd02d7, on debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0)
mysql:         /usr/sbin/mysqld  Ver 8.4.13 for Linux on aarch64 (MySQL Community Server - GPL) (mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378)
caddy:         v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0)
k6:            k6 v2.3.0 (commit/e088784614, go1.27.1, linux/arm64) (grafana/k6:2.3.0@sha256:2dd4756ec6e14e62778916e1eb850108e4b499304c02df56760fa0bdb0fba0b8)
image daravel: sha256:008e9e1ebe30cf5fe8edbb4815fef2aa134da7a0557f3c2d611f19917b9121d0, linux/arm64
image laravel-php: sha256:3bc43c0505a18055d9375e4ac0b6f14489fc3e74696ecb485dfd8624ac62d1f8, linux/arm64
image laravel-go: sha256:6d9b4d942d2fd4d22f02f76923fae4c587d61825a2bb81c50a26dad4fbaa845b, linux/arm64
image laravel-rust: sha256:47802e1936cb02f284344ebf942c2ce983612e0bb1e2457bc9b4958d6c2b6ed8, linux/arm64
apps:          daravel daravel-native laravel-php laravel-go laravel-rust (daravel-native: the daravel image with DARAVEL_ENGINE=native)
limits:        app 1 core (0), 4 GiB; MySQL 3 cores (1-3), 4 GiB, fresh per run; proxy 3 cores (1-3), 2 GiB, fresh per run; k6 3 cores (1-3), 4g; nofile 65536:524288 (k6 65536)
network:       one internal Docker network, no published ports, plain HTTP
== round 2
date:          2026-12-31T04:52:23Z
commit:        1c1a5868b6119dbd76e3af99a9dbaa1db59e392c
machine:       aarch64 Linux 7.0.0-1020-azure, Neoverse-V3, 4 cores, 4 threads, 15 GiB, virtualised: microsoft
docker:        28.0.4, pinned cores
upstream:      laravel/laravel-framework-benchmarking-2026@820bd6cde24f4b7cd7d0956874f724309ea0cb3e (files checked by bench/chirper-run/upstream.sha256)
daravel:       daravel 1.36.2, daravel_mysql 1.36.2, daravel_native 1.36.2, dartisan_cli 1.36.2, mysql_dart vendored in daravel_mysql (pub.dev, bench/chirper/pubspec.lock)
dart:          AOT (dart:3.14.5@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef, on debian:bookworm-20261218-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c)
laravel php:   Laravel Framework 13.42.0, octane v2.24.0
php:           PHP 8.5.13 (cli) (built: Nov 24 2026 04:23:11) (ZTS)
frankenphp:    FrankenPHP v1.14.1 PHP 8.5.13 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (dunglas/frankenphp:1.14.1-php8.5-trixie@sha256:94e4b93b374810913d093166f516a04622bb93129808e6fa7ebbe1f20a2e6a7b)
laravel go:    go.laravel.com v0.1.1 (golang:1.27.4-alpine3.23@sha256:f70850ef6ce341e8b6427f677049145d63c0b7ce002d4d7e3d464828b1b96dcd, on alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2)
laravel rust:  laravel-rust 0.1.0 (rust:1.99.1-slim-trixie@sha256:f6c4a35d21dbb3c89d7a8d056c193e94fc09037f2b58dd858b09c39a47dd02d7, on debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0)
mysql:         /usr/sbin/mysqld  Ver 8.4.13 for Linux on aarch64 (MySQL Community Server - GPL) (mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378)
caddy:         v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0)
k6:            k6 v2.3.0 (commit/e088784614, go1.27.1, linux/arm64) (grafana/k6:2.3.0@sha256:2dd4756ec6e14e62778916e1eb850108e4b499304c02df56760fa0bdb0fba0b8)
image daravel: sha256:a464e41d817233cd37eb08ac2eb67a9568c2c97e9b508eac8a90d114992a7c5a, linux/arm64
image laravel-php: sha256:c386d1b06c6d3c0414da672682c85cdda0de023eb787eb68d6c53b48cf61dc83, linux/arm64
image laravel-go: sha256:4a6f221eb2f727b307d6bd6fe16085c04e57787b3efab01377b3152a8b6ceb36, linux/arm64
image laravel-rust: sha256:9cc0f5012b8cb54fccdeb73bc822d7df0bf5dec6ccea10133f65f1f0cc69bc38, linux/arm64
apps:          daravel daravel-native laravel-php laravel-go laravel-rust (daravel-native: the daravel image with DARAVEL_ENGINE=native)
limits:        app 1 core (0), 4 GiB; MySQL 3 cores (1-3), 4 GiB, fresh per run; proxy 3 cores (1-3), 2 GiB, fresh per run; k6 3 cores (1-3), 4g; nofile 65536:524288 (k6 65536)
network:       one internal Docker network, no published ports, plain HTTP
== round 3
date:          2026-12-31T04:54:52Z
commit:        1c1a5868b6119dbd76e3af99a9dbaa1db59e392c
machine:       aarch64 Linux 7.0.0-1020-azure, Neoverse-N2, 4 cores, 4 threads, 15 GiB, virtualised: microsoft
docker:        28.0.4, pinned cores
upstream:      laravel/laravel-framework-benchmarking-2026@820bd6cde24f4b7cd7d0956874f724309ea0cb3e (files checked by bench/chirper-run/upstream.sha256)
daravel:       daravel 1.36.2, daravel_mysql 1.36.2, daravel_native 1.36.2, dartisan_cli 1.36.2, mysql_dart vendored in daravel_mysql (pub.dev, bench/chirper/pubspec.lock)
dart:          AOT (dart:3.14.5@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef, on debian:bookworm-20261218-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c)
laravel php:   Laravel Framework 13.42.0, octane v2.24.0
php:           PHP 8.5.13 (cli) (built: Nov 24 2026 04:23:11) (ZTS)
frankenphp:    FrankenPHP v1.14.1 PHP 8.5.13 Caddy v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (dunglas/frankenphp:1.14.1-php8.5-trixie@sha256:94e4b93b374810913d093166f516a04622bb93129808e6fa7ebbe1f20a2e6a7b)
laravel go:    go.laravel.com v0.1.1 (golang:1.27.4-alpine3.23@sha256:f70850ef6ce341e8b6427f677049145d63c0b7ce002d4d7e3d464828b1b96dcd, on alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2)
laravel rust:  laravel-rust 0.1.0 (rust:1.99.1-slim-trixie@sha256:f6c4a35d21dbb3c89d7a8d056c193e94fc09037f2b58dd858b09c39a47dd02d7, on debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0)
mysql:         /usr/sbin/mysqld  Ver 8.4.13 for Linux on aarch64 (MySQL Community Server - GPL) (mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378)
caddy:         v2.11.9 h1:bhZtcRKQOq0fuLvEgCdPYvUxXyGn9kzjG4lh2332DTE= (caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0)
k6:            k6 v2.3.0 (commit/e088784614, go1.27.1, linux/arm64) (grafana/k6:2.3.0@sha256:2dd4756ec6e14e62778916e1eb850108e4b499304c02df56760fa0bdb0fba0b8)
image daravel: sha256:60cda886f9edcbb9282b6ab33c197551ad0fb193eba302750d71d1a8204b20d2, linux/arm64
image laravel-php: sha256:a84e66cb54c82c0f27a20d983cea9a1b96b707c78abbcf00aa59ffa240fb25ac, linux/arm64
image laravel-go: sha256:73ce3b56ae78d83c5cb9c60464fd7cdddfb4446e846ce1ff2cf64d2d40487f49, linux/arm64
image laravel-rust: sha256:9694dd4ca08b16afcbbc34f241c223fc0f9a796c6270e9993d95bd0fd8f15782, linux/arm64
apps:          daravel daravel-native laravel-php laravel-go laravel-rust (daravel-native: the daravel image with DARAVEL_ENGINE=native)
limits:        app 1 core (0), 4 GiB; MySQL 3 cores (1-3), 4 GiB, fresh per run; proxy 3 cores (1-3), 2 GiB, fresh per run; k6 3 cores (1-3), 4g; nofile 65536:524288 (k6 65536)
network:       one internal Docker network, no published ports, plain HTTP
```
