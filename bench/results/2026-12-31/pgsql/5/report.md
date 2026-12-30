
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 10441 req/s, p99 10 ms, 0.7 cores | 4353 req/s, p99 18 ms, 1.0 cores | 2589 req/s, p99 30 ms, 1.0 cores | 368 req/s, p99 227 ms, 0.7 cores | – | 5092 req/s, p99 48 ms, 1.0 cores | 6572 req/s, p99 14 ms, 0.9 cores | 11.8× |
| validation + insert | 1329 req/s, p99 56 ms, 0.5 cores | 1304 req/s, p99 60 ms, 0.6 cores | 813 req/s, p99 89 ms, 0.7 cores | 196 req/s, p99 349 ms, 0.6 cores | – | 1846 req/s, p99 136 ms, 0.9 cores | 2321 req/s, p99 32 ms, 0.8 cores | 6.7× |
| eager loading (20 posts) | 1378 req/s, p99 59 ms, 0.9 cores | 906 req/s, p99 79 ms, 1.0 cores | 343 req/s, p99 207 ms, 1.1 cores | 92 req/s, p99 737 ms, 0.7 cores | – | 780 req/s, p99 201 ms, 1.0 cores | 1300 req/s, p99 59 ms, 1.0 cores | 9.8× |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9690 req/s, p99 13 ms, 0.8 cores | 4987 req/s, p99 18 ms, 1.3 cores | 3252 req/s, p99 29 ms, 1.4 cores | 565 req/s, p99 145 ms, 1.4 cores | 163 req/s, p99 447 ms, 1.0 cores | 5697 req/s, p99 40 ms, 1.4 cores | 7394 req/s, p99 11 ms, 1.3 cores | 8.8× |
| validation + insert | 2264 req/s, p99 39 ms, 0.7 cores | 2120 req/s, p99 36 ms, 0.9 cores | 1193 req/s, p99 65 ms, 1.1 cores | 325 req/s, p99 264 ms, 1.1 cores | 142 req/s, p99 466 ms, 1.0 cores | 1952 req/s, p99 128 ms, 1.1 cores | 2293 req/s, p99 34 ms, 0.9 cores | 6.5× |
| eager loading (20 posts) | 1374 req/s, p99 76 ms, 1.1 cores | 1036 req/s, p99 91 ms, 1.3 cores | 444 req/s, p99 180 ms, 1.6 cores | 155 req/s, p99 449 ms, 1.4 cores | 93 req/s, p99 726 ms, 1.3 cores | 957 req/s, p99 174 ms, 1.5 cores | 1472 req/s, p99 58 ms, 1.2 cores | 6.7× |
