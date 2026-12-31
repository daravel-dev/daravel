
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 10463 req/s, p99 9.9 ms, 0.7 cores | 4476 req/s, p99 18 ms, 1.0 cores | 2563 req/s, p99 31 ms, 1.0 cores | 368 req/s, p99 210 ms, 0.7 cores | – | 4996 req/s, p99 49 ms, 1.0 cores | 7219 req/s, p99 12 ms, 1.0 cores | 12.2× |
| validation + insert | 1343 req/s, p99 54 ms, 0.5 cores | 1274 req/s, p99 58 ms, 0.6 cores | 819 req/s, p99 89 ms, 0.7 cores | 192 req/s, p99 428 ms, 0.6 cores | – | 1801 req/s, p99 136 ms, 0.9 cores | 2334 req/s, p99 31 ms, 0.7 cores | 6.6× |
| eager loading (20 posts) | 1334 req/s, p99 62 ms, 0.9 cores | 899 req/s, p99 81 ms, 1.0 cores | 340 req/s, p99 205 ms, 1.1 cores | 92 req/s, p99 716 ms, 0.7 cores | – | 772 req/s, p99 209 ms, 1.0 cores | 1393 req/s, p99 53 ms, 1.0 cores | 9.8× |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9874 req/s, p99 12 ms, 0.8 cores | 5251 req/s, p99 18 ms, 1.3 cores | 3228 req/s, p99 28 ms, 1.4 cores | 593 req/s, p99 126 ms, 1.3 cores | 164 req/s, p99 446 ms, 1.0 cores | 5777 req/s, p99 41 ms, 1.4 cores | 7447 req/s, p99 11 ms, 1.3 cores | 8.9× |
| validation + insert | 2268 req/s, p99 34 ms, 0.7 cores | 2115 req/s, p99 37 ms, 0.9 cores | 1207 req/s, p99 62 ms, 1.1 cores | 338 req/s, p99 210 ms, 1.1 cores | 141 req/s, p99 502 ms, 1.1 cores | 1934 req/s, p99 131 ms, 1.1 cores | 2294 req/s, p99 32 ms, 0.9 cores | 6.3× |
| eager loading (20 posts) | 1369 req/s, p99 78 ms, 1.1 cores | 1052 req/s, p99 106 ms, 1.2 cores | 452 req/s, p99 168 ms, 1.6 cores | 160 req/s, p99 447 ms, 1.4 cores | 95 req/s, p99 694 ms, 1.3 cores | 974 req/s, p99 165 ms, 1.5 cores | 1541 req/s, p99 51 ms, 1.3 cores | 6.6× |
