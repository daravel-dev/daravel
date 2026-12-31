
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 27302 req/s, p99 4.1 ms, 1.0 cores | 9441 req/s, p99 8.6 ms, 1.1 cores | 6110 req/s, p99 13 ms, 1.1 cores | 821 req/s, p99 85 ms, 1.2 cores | – | 10661 req/s, p99 10 ms, 1.0 cores | 17479 req/s, p99 4.7 ms, 1.0 cores | 11.5× |
| JSON + one query | 14135 req/s, p99 6.3 ms, 1.0 cores | 6027 req/s, p99 12 ms, 1.1 cores | 4406 req/s, p99 17 ms, 1.1 cores | 659 req/s, p99 110 ms, 1.2 cores | – | 4553 req/s, p99 19 ms, 1.0 cores | 7576 req/s, p99 9.6 ms, 1.3 cores | 9.1× |
| validation + insert | 6476 req/s, p99 22 ms, 0.9 cores | 3262 req/s, p99 40 ms, 1.0 cores | 2963 req/s, p99 34 ms, 1.0 cores | 482 req/s, p99 148 ms, 1.1 cores | – | 2488 req/s, p99 719 ms, 0.9 cores | 2314 req/s, p99 83 ms, 1.3 cores | 6.8× |
| eager loading (20 posts) | 1520 req/s, p99 50 ms, 1.0 cores | 1249 req/s, p99 59 ms, 1.0 cores | 747 req/s, p99 94 ms, 1.0 cores | 136 req/s, p99 510 ms, 1.1 cores | – | 768 req/s, p99 2340 ms, 1.0 cores | 1481 req/s, p99 53 ms, 1.7 cores | 9.2× |
| rate limited route | 24257 req/s, p99 4.3 ms, 1.0 cores | 7889 req/s, p99 9.6 ms, 1.1 cores | 6012 req/s, p99 13 ms, 1.1 cores | 624 req/s, p99 109 ms, 1.2 cores | – | 8386 req/s, p99 12 ms, 1.0 cores | 12352 req/s, p99 6.3 ms, 1.0 cores | 12.6× |
| token + rate limit + cache | 8260 req/s, p99 10 ms, 1.0 cores | 3967 req/s, p99 19 ms, 1.1 cores | – | 407 req/s, p99 172 ms, 1.1 cores | – | 2920 req/s, p99 480 ms, 1.0 cores | 4370 req/s, p99 19 ms, 1.3 cores | 9.7× |
| login (bcrypt) | 35 req/s, p99 1998 ms, 1.9 cores | 36 req/s, p99 1880 ms, 1.9 cores | 36 req/s, p99 1967 ms, 2.0 cores | 19 req/s, p99 3401 ms, 1.0 cores | – | 18 req/s, p99 4609 ms, 1.0 cores | 31 req/s, p99 2220 ms, 2.0 cores | 1.9× |

### 2 workers

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 29886 req/s, p99 5.0 ms, 1.6 cores | 14062 req/s, p99 7.4 ms, 1.9 cores | 8747 req/s, p99 10 ms, 1.9 cores | 1292 req/s, p99 62 ms, 1.9 cores | 593 req/s, p99 131 ms, 2.0 cores | 14699 req/s, p99 25 ms, 1.9 cores | 23845 req/s, p99 4.5 ms, 1.9 cores | 10.9× |
| JSON + one query | 17806 req/s, p99 5.7 ms, 1.9 cores | 9253 req/s, p99 11 ms, 2.0 cores | 6600 req/s, p99 12 ms, 1.9 cores | 996 req/s, p99 73 ms, 2.0 cores | 393 req/s, p99 195 ms, 2.0 cores | 6997 req/s, p99 46 ms, 2.0 cores | 12129 req/s, p99 9.5 ms, 2.0 cores | 9.3× |
| validation + insert | 4618 req/s, p99 30 ms, 0.9 cores | 3068 req/s, p99 34 ms, 1.1 cores | 2556 req/s, p99 37 ms, 1.1 cores | 719 req/s, p99 106 ms, 1.9 cores | 295 req/s, p99 251 ms, 1.8 cores | 2690 req/s, p99 88 ms, 1.4 cores | 2636 req/s, p99 79 ms, 1.4 cores | 4.3× |
| eager loading (20 posts) | 2423 req/s, p99 36 ms, 1.9 cores | 2073 req/s, p99 38 ms, 2.0 cores | 1136 req/s, p99 69 ms, 1.9 cores | 225 req/s, p99 393 ms, 2.0 cores | 162 req/s, p99 456 ms, 2.0 cores | 1221 req/s, p99 137 ms, 1.9 cores | 1527 req/s, p99 52 ms, 2.0 cores | 9.2× |
| rate limited route | 25187 req/s, p99 5.2 ms, 1.8 cores | 13574 req/s, p99 9.2 ms, 1.9 cores | 9902 req/s, p99 11 ms, 1.9 cores | 1016 req/s, p99 81 ms, 2.0 cores | 509 req/s, p99 169 ms, 2.0 cores | 12408 req/s, p99 30 ms, 1.9 cores | 17174 req/s, p99 8.7 ms, 2.0 cores | 13.4× |
| token + rate limit + cache | 9894 req/s, p99 11 ms, 1.9 cores | 6462 req/s, p99 16 ms, 1.9 cores | – | 661 req/s, p99 113 ms, 2.0 cores | 304 req/s, p99 266 ms, 2.0 cores | 4729 req/s, p99 102 ms, 2.0 cores | 7702 req/s, p99 16 ms, 2.0 cores | 9.8× |
| login (bcrypt) | 36 req/s, p99 1938 ms, 2.0 cores | 36 req/s, p99 2337 ms, 2.0 cores | 36 req/s, p99 2995 ms, 2.0 cores | 36 req/s, p99 1813 ms, 2.0 cores | 34 req/s, p99 1983 ms, 2.0 cores | 32 req/s, p99 2854 ms, 2.0 cores | 31 req/s, p99 2644 ms, 2.0 cores | 1.0× |
