
### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5014 req/s, p99 13 ms, 1.0 cores | 986 req/s, p99 61 ms, 1.2 cores | – | 10531 req/s, p99 14 ms, 0.9 cores | 21160 req/s, p99 3.1 ms, 1.0 cores | 5.1× |
| validation + insert | 2619 req/s, p99 22 ms, 0.9 cores | 574 req/s, p99 89 ms, 1.0 cores | – | 5044 req/s, p99 35 ms, 1.0 cores | 6993 req/s, p99 18 ms, 1.0 cores | 4.6× |
| eager loading (20 posts) | 514 req/s, p99 115 ms, 1.3 cores | 209 req/s, p99 234 ms, 1.0 cores | – | 1615 req/s, p99 70 ms, 1.0 cores | 3386 req/s, p99 15 ms, 1.0 cores | 2.5× |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13690 req/s, p99 6.8 ms, 2.8 cores | 3192 req/s, p99 18 ms, 3.5 cores | 492 req/s, p99 112 ms, 1.8 cores | 25626 req/s, p99 6.3 ms, 2.9 cores | 37659 req/s, p99 2.3 ms, 2.6 cores | 4.3× |
| validation + insert | 5954 req/s, p99 12 ms, 2.5 cores | 2061 req/s, p99 26 ms, 3.3 cores | 444 req/s, p99 123 ms, 2.0 cores | 8127 req/s, p99 22 ms, 2.3 cores | 10088 req/s, p99 7.0 ms, 2.0 cores | 2.9× |
| eager loading (20 posts) | 1056 req/s, p99 78 ms, 3.0 cores | 802 req/s, p99 63 ms, 3.6 cores | 311 req/s, p99 177 ms, 2.4 cores | 3850 req/s, p99 29 ms, 3.0 cores | 7043 req/s, p99 8.8 ms, 2.8 cores | 1.3× |
