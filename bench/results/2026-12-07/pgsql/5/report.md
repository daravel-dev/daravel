
### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5279 req/s, p99 15 ms, 1.0 cores | 989 req/s, p99 51 ms, 1.2 cores | – | 10561 req/s, p99 14 ms, 0.9 cores | 21920 req/s, p99 3.0 ms, 1.0 cores | 5.3× |
| validation + insert | 2821 req/s, p99 21 ms, 1.0 cores | 609 req/s, p99 85 ms, 1.0 cores | – | 5079 req/s, p99 35 ms, 1.0 cores | 7102 req/s, p99 7.6 ms, 1.0 cores | 4.6× |
| eager loading (20 posts) | 530 req/s, p99 115 ms, 1.3 cores | 207 req/s, p99 237 ms, 1.0 cores | – | 1640 req/s, p99 69 ms, 1.0 cores | 3371 req/s, p99 15 ms, 1.0 cores | 2.6× |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13471 req/s, p99 8.6 ms, 2.7 cores | 3193 req/s, p99 18 ms, 3.5 cores | 489 req/s, p99 113 ms, 1.8 cores | 25628 req/s, p99 6.1 ms, 2.9 cores | 37484 req/s, p99 2.3 ms, 2.6 cores | 4.2× |
| validation + insert | 5978 req/s, p99 19 ms, 2.5 cores | 2048 req/s, p99 26 ms, 3.3 cores | 436 req/s, p99 131 ms, 2.0 cores | 8349 req/s, p99 20 ms, 2.4 cores | 10374 req/s, p99 5.8 ms, 2.1 cores | 2.9× |
| eager loading (20 posts) | 988 req/s, p99 77 ms, 3.0 cores | 804 req/s, p99 63 ms, 3.6 cores | 309 req/s, p99 175 ms, 2.4 cores | 3842 req/s, p99 28 ms, 3.0 cores | 6986 req/s, p99 9.3 ms, 2.8 cores | 1.2× |
