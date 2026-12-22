
### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5042 req/s, p99 13 ms, 0.9 cores | 986 req/s, p99 51 ms, 1.2 cores | – | 10531 req/s, p99 14 ms, 0.9 cores | 22269 req/s, p99 3.0 ms, 1.0 cores | 5.1× |
| validation + insert | 2674 req/s, p99 22 ms, 1.0 cores | 569 req/s, p99 93 ms, 1.0 cores | – | 5012 req/s, p99 35 ms, 1.0 cores | 7639 req/s, p99 7.4 ms, 1.0 cores | 4.7× |
| eager loading (20 posts) | 509 req/s, p99 114 ms, 1.3 cores | 207 req/s, p99 237 ms, 1.0 cores | – | 1636 req/s, p99 67 ms, 1.0 cores | 3356 req/s, p99 16 ms, 1.0 cores | 2.5× |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13713 req/s, p99 5.5 ms, 2.8 cores | 3199 req/s, p99 18 ms, 3.5 cores | 491 req/s, p99 116 ms, 1.8 cores | 25814 req/s, p99 6.1 ms, 2.9 cores | 38554 req/s, p99 2.3 ms, 2.5 cores | 4.3× |
| validation + insert | 6026 req/s, p99 17 ms, 2.5 cores | 2055 req/s, p99 26 ms, 3.3 cores | 444 req/s, p99 123 ms, 2.0 cores | 8361 req/s, p99 20 ms, 2.4 cores | 9995 req/s, p99 6.4 ms, 2.0 cores | 2.9× |
| eager loading (20 posts) | 1002 req/s, p99 78 ms, 3.0 cores | 809 req/s, p99 63 ms, 3.6 cores | 311 req/s, p99 172 ms, 2.4 cores | 3869 req/s, p99 28 ms, 3.0 cores | 7048 req/s, p99 8.6 ms, 2.8 cores | 1.2× |
