
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 28055 req/s, p99 4.0 ms, 1.0 cores | 9155 req/s, p99 8.9 ms, 1.1 cores | 6103 req/s, p99 16 ms, 1.1 cores | 809 req/s, p99 89 ms, 1.2 cores | – | 10563 req/s, p99 11 ms, 1.0 cores | 18139 req/s, p99 4.6 ms, 1.0 cores | 11.3× |
| JSON + one query | 14377 req/s, p99 6.2 ms, 1.0 cores | 6098 req/s, p99 12 ms, 1.1 cores | 4454 req/s, p99 16 ms, 1.1 cores | 619 req/s, p99 112 ms, 1.2 cores | – | 4470 req/s, p99 19 ms, 1.0 cores | 7469 req/s, p99 9.9 ms, 1.3 cores | 9.9× |
| validation + insert | 6477 req/s, p99 21 ms, 0.9 cores | 3383 req/s, p99 30 ms, 1.0 cores | 2844 req/s, p99 35 ms, 1.0 cores | 452 req/s, p99 157 ms, 1.1 cores | – | 2522 req/s, p99 718 ms, 0.9 cores | 2267 req/s, p99 87 ms, 1.3 cores | 7.5× |
| eager loading (20 posts) | 1495 req/s, p99 56 ms, 1.0 cores | 1166 req/s, p99 57 ms, 1.0 cores | 744 req/s, p99 96 ms, 1.0 cores | 150 req/s, p99 434 ms, 1.1 cores | – | 792 req/s, p99 2352 ms, 1.0 cores | 1451 req/s, p99 52 ms, 1.6 cores | 7.8× |
| rate limited route | 24467 req/s, p99 4.4 ms, 1.0 cores | 7941 req/s, p99 9.9 ms, 1.1 cores | 5903 req/s, p99 13 ms, 1.1 cores | 668 req/s, p99 114 ms, 1.2 cores | – | 8227 req/s, p99 12 ms, 1.0 cores | 12551 req/s, p99 6.2 ms, 1.0 cores | 11.9× |
| token + rate limit + cache | 8247 req/s, p99 9.8 ms, 1.0 cores | 3663 req/s, p99 24 ms, 1.1 cores | – | 438 req/s, p99 164 ms, 1.1 cores | – | 2930 req/s, p99 469 ms, 1.0 cores | 4488 req/s, p99 18 ms, 1.3 cores | 8.4× |
| login (bcrypt) | 36 req/s, p99 1804 ms, 1.9 cores | 36 req/s, p99 1878 ms, 1.9 cores | 37 req/s, p99 1931 ms, 2.0 cores | 19 req/s, p99 3510 ms, 1.0 cores | – | 18 req/s, p99 4477 ms, 1.0 cores | 31 req/s, p99 2797 ms, 2.0 cores | 1.9× |

### 2 workers

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 30378 req/s, p99 4.9 ms, 1.6 cores | 14377 req/s, p99 7.2 ms, 2.0 cores | 8931 req/s, p99 11 ms, 1.9 cores | 1298 req/s, p99 65 ms, 1.9 cores | 582 req/s, p99 131 ms, 2.0 cores | 15068 req/s, p99 23 ms, 1.9 cores | 23558 req/s, p99 4.5 ms, 1.9 cores | 11.1× |
| JSON + one query | 17362 req/s, p99 6.2 ms, 1.9 cores | 9355 req/s, p99 9.5 ms, 2.0 cores | 6794 req/s, p99 12 ms, 1.9 cores | 986 req/s, p99 79 ms, 2.0 cores | 388 req/s, p99 198 ms, 2.0 cores | 7138 req/s, p99 60 ms, 2.0 cores | 11943 req/s, p99 10.0 ms, 2.0 cores | 9.5× |
| validation + insert | 4955 req/s, p99 31 ms, 0.9 cores | 3086 req/s, p99 30 ms, 1.1 cores | 2611 req/s, p99 33 ms, 1.1 cores | 716 req/s, p99 110 ms, 1.9 cores | 295 req/s, p99 245 ms, 1.7 cores | 2653 req/s, p99 79 ms, 1.4 cores | 2731 req/s, p99 75 ms, 1.4 cores | 4.3× |
| eager loading (20 posts) | 2479 req/s, p99 39 ms, 1.9 cores | 2028 req/s, p99 53 ms, 2.0 cores | 1126 req/s, p99 65 ms, 1.9 cores | 233 req/s, p99 353 ms, 2.0 cores | 162 req/s, p99 447 ms, 2.0 cores | 1226 req/s, p99 137 ms, 1.9 cores | 1468 req/s, p99 58 ms, 2.0 cores | 8.7× |
| rate limited route | 24710 req/s, p99 6.5 ms, 1.8 cores | 13924 req/s, p99 9.2 ms, 1.9 cores | 9885 req/s, p99 11 ms, 1.9 cores | 1024 req/s, p99 79 ms, 2.0 cores | 518 req/s, p99 170 ms, 2.0 cores | 12577 req/s, p99 30 ms, 1.9 cores | 17447 req/s, p99 8.7 ms, 2.0 cores | 13.6× |
| token + rate limit + cache | 9828 req/s, p99 12 ms, 1.9 cores | 6494 req/s, p99 17 ms, 1.9 cores | – | 672 req/s, p99 107 ms, 2.0 cores | 308 req/s, p99 241 ms, 2.0 cores | 4749 req/s, p99 100 ms, 1.9 cores | 7787 req/s, p99 16 ms, 2.0 cores | 9.7× |
| login (bcrypt) | 37 req/s, p99 2401 ms, 2.0 cores | 36 req/s, p99 2926 ms, 2.0 cores | 36 req/s, p99 2699 ms, 2.0 cores | 34 req/s, p99 2071 ms, 2.0 cores | 34 req/s, p99 1992 ms, 2.0 cores | 32 req/s, p99 2620 ms, 2.0 cores | 32 req/s, p99 2309 ms, 2.0 cores | 1.1× |
