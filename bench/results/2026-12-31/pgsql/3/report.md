
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 10415 req/s, p99 10 ms, 0.7 cores | 4446 req/s, p99 17 ms, 1.0 cores | 2559 req/s, p99 31 ms, 1.0 cores | 364 req/s, p99 187 ms, 0.7 cores | – | 4794 req/s, p99 51 ms, 1.0 cores | 6346 req/s, p99 13 ms, 0.9 cores | 12.2× |
| validation + insert | 1356 req/s, p99 54 ms, 0.5 cores | 1325 req/s, p99 54 ms, 0.6 cores | 822 req/s, p99 92 ms, 0.7 cores | 192 req/s, p99 346 ms, 0.6 cores | – | 1852 req/s, p99 135 ms, 0.9 cores | 2270 req/s, p99 38 ms, 0.7 cores | 6.9× |
| eager loading (20 posts) | 1325 req/s, p99 66 ms, 0.9 cores | 863 req/s, p99 84 ms, 1.0 cores | 345 req/s, p99 197 ms, 1.1 cores | 93 req/s, p99 700 ms, 0.7 cores | – | 594 req/s, p99 259 ms, 0.8 cores | 814 req/s, p99 98 ms, 0.6 cores | 9.3× |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9444 req/s, p99 13 ms, 0.8 cores | 5140 req/s, p99 19 ms, 1.3 cores | 3290 req/s, p99 28 ms, 1.4 cores | 605 req/s, p99 130 ms, 1.3 cores | 163 req/s, p99 413 ms, 1.0 cores | 5736 req/s, p99 41 ms, 1.4 cores | 7443 req/s, p99 11 ms, 1.3 cores | 8.5× |
| validation + insert | 2271 req/s, p99 33 ms, 0.7 cores | 2042 req/s, p99 38 ms, 0.9 cores | 1182 req/s, p99 67 ms, 1.1 cores | 339 req/s, p99 200 ms, 1.1 cores | 141 req/s, p99 472 ms, 1.0 cores | 1943 req/s, p99 127 ms, 1.1 cores | 2303 req/s, p99 32 ms, 0.9 cores | 6.0× |
| eager loading (20 posts) | 1337 req/s, p99 74 ms, 1.1 cores | 1061 req/s, p99 80 ms, 1.3 cores | 453 req/s, p99 172 ms, 1.5 cores | 150 req/s, p99 489 ms, 1.4 cores | 95 req/s, p99 700 ms, 1.3 cores | 969 req/s, p99 158 ms, 1.5 cores | 1481 req/s, p99 51 ms, 1.3 cores | 7.1× |
