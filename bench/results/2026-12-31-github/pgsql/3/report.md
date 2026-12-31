
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 26655 req/s, p99 3.3 ms, 0.4 cores | 10067 req/s, p99 7.3 ms, 0.6 cores | 6068 req/s, p99 12 ms, 0.7 cores | 1076 req/s, p99 98 ms, 0.9 cores | 199 req/s, p99 331 ms, 0.5 cores | 14278 req/s, p99 8.6 ms, 0.8 cores | 26804 req/s, p99 3.6 ms, 0.6 cores | 9.4× |
| validation + insert | 6536 req/s, p99 10 ms, 0.5 cores | 5004 req/s, p99 14 ms, 0.6 cores | 2751 req/s, p99 25 ms, 0.7 cores | 702 req/s, p99 97 ms, 0.8 cores | 178 req/s, p99 368 ms, 0.5 cores | 4289 req/s, p99 56 ms, 0.6 cores | 5601 req/s, p99 12 ms, 0.5 cores | 7.1× |
| eager loading (20 posts) | 2501 req/s, p99 32 ms, 0.7 cores | 1734 req/s, p99 45 ms, 0.7 cores | 619 req/s, p99 112 ms, 0.8 cores | 253 req/s, p99 375 ms, 0.9 cores | 112 req/s, p99 593 ms, 0.6 cores | 1755 req/s, p99 453 ms, 0.8 cores | 1221 req/s, p99 69 ms, 0.3 cores | 6.9× |
