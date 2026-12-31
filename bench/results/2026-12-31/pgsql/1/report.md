
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9960 req/s, p99 10 ms, 0.8 cores | 4420 req/s, p99 18 ms, 1.0 cores | 2595 req/s, p99 29 ms, 1.0 cores | 364 req/s, p99 192 ms, 0.7 cores | – | 4920 req/s, p99 48 ms, 1.0 cores | 7206 req/s, p99 11 ms, 1.0 cores | 12.1× |
| validation + insert | 1250 req/s, p99 61 ms, 0.4 cores | 1291 req/s, p99 61 ms, 0.6 cores | 805 req/s, p99 88 ms, 0.7 cores | 189 req/s, p99 351 ms, 0.6 cores | – | 1834 req/s, p99 138 ms, 0.9 cores | 2311 req/s, p99 32 ms, 0.7 cores | 6.8× |
| eager loading (20 posts) | 1336 req/s, p99 62 ms, 0.9 cores | 895 req/s, p99 80 ms, 1.0 cores | 343 req/s, p99 202 ms, 1.1 cores | 91 req/s, p99 718 ms, 0.7 cores | – | 770 req/s, p99 196 ms, 1.0 cores | 1365 req/s, p99 58 ms, 1.0 cores | 9.8× |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9943 req/s, p99 12 ms, 0.8 cores | 5047 req/s, p99 21 ms, 1.3 cores | 3149 req/s, p99 31 ms, 1.4 cores | 613 req/s, p99 120 ms, 1.4 cores | 159 req/s, p99 461 ms, 1.0 cores | 5671 req/s, p99 42 ms, 1.4 cores | 7164 req/s, p99 11 ms, 1.3 cores | 8.2× |
| validation + insert | 2231 req/s, p99 34 ms, 0.7 cores | 1693 req/s, p99 74 ms, 0.9 cores | 1194 req/s, p99 68 ms, 1.0 cores | 336 req/s, p99 226 ms, 1.1 cores | 137 req/s, p99 519 ms, 1.0 cores | 1968 req/s, p99 128 ms, 1.1 cores | 2303 req/s, p99 32 ms, 0.9 cores | 5.0× |
| eager loading (20 posts) | 1405 req/s, p99 72 ms, 1.1 cores | 888 req/s, p99 96 ms, 1.3 cores | 449 req/s, p99 170 ms, 1.5 cores | 155 req/s, p99 440 ms, 1.4 cores | 94 req/s, p99 700 ms, 1.3 cores | 955 req/s, p99 164 ms, 1.5 cores | 1454 req/s, p99 55 ms, 1.3 cores | 5.7× |
