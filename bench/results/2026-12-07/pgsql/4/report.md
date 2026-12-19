
### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5248 req/s, p99 12 ms, 1.0 cores | 988 req/s, p99 50 ms, 1.2 cores | – | 10803 req/s, p99 14 ms, 0.9 cores | 21994 req/s, p99 3.0 ms, 1.0 cores | 5.3× |
| validation + insert | 2650 req/s, p99 21 ms, 0.9 cores | 573 req/s, p99 92 ms, 1.0 cores | – | 4893 req/s, p99 36 ms, 1.0 cores | 7523 req/s, p99 7.4 ms, 1.0 cores | 4.6× |
| eager loading (20 posts) | 494 req/s, p99 119 ms, 1.3 cores | 211 req/s, p99 233 ms, 1.0 cores | – | 1621 req/s, p99 70 ms, 1.0 cores | 3394 req/s, p99 15 ms, 1.0 cores | 2.3× |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13410 req/s, p99 8.3 ms, 2.8 cores | 3211 req/s, p99 18 ms, 3.5 cores | 492 req/s, p99 111 ms, 1.8 cores | 25750 req/s, p99 6.3 ms, 2.9 cores | 38147 req/s, p99 2.2 ms, 2.5 cores | 4.2× |
| validation + insert | 5946 req/s, p99 13 ms, 2.4 cores | 2065 req/s, p99 26 ms, 3.3 cores | 444 req/s, p99 123 ms, 2.0 cores | 8351 req/s, p99 20 ms, 2.4 cores | 10315 req/s, p99 5.9 ms, 2.1 cores | 2.9× |
| eager loading (20 posts) | 1022 req/s, p99 80 ms, 2.9 cores | 808 req/s, p99 63 ms, 3.6 cores | 312 req/s, p99 173 ms, 2.4 cores | 3817 req/s, p99 29 ms, 3.0 cores | 7031 req/s, p99 8.8 ms, 2.8 cores | 1.3× |
