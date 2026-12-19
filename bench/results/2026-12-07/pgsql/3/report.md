
### 1 worker, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 5392 req/s, p99 13 ms, 1.0 cores | 983 req/s, p99 54 ms, 1.2 cores | – | 10549 req/s, p99 14 ms, 0.8 cores | 21515 req/s, p99 3.1 ms, 1.0 cores | 5.5× |
| validation + insert | 2418 req/s, p99 50 ms, 0.9 cores | 560 req/s, p99 91 ms, 1.0 cores | – | 5021 req/s, p99 35 ms, 1.0 cores | 7227 req/s, p99 7.5 ms, 1.0 cores | 4.3× |
| eager loading (20 posts) | 504 req/s, p99 116 ms, 1.3 cores | 207 req/s, p99 235 ms, 1.0 cores | – | 1660 req/s, p99 67 ms, 1.0 cores | 3401 req/s, p99 15 ms, 1.0 cores | 2.4× |

### 4 workers, 64 connections

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| JSON + one query | 13605 req/s, p99 5.8 ms, 2.8 cores | 3185 req/s, p99 18 ms, 3.5 cores | 486 req/s, p99 115 ms, 1.8 cores | 25695 req/s, p99 6.2 ms, 2.9 cores | 37405 req/s, p99 2.4 ms, 2.5 cores | 4.3× |
| validation + insert | 6032 req/s, p99 14 ms, 2.5 cores | 2046 req/s, p99 27 ms, 3.3 cores | 445 req/s, p99 123 ms, 2.0 cores | 8349 req/s, p99 20 ms, 2.4 cores | 10242 req/s, p99 6.1 ms, 2.0 cores | 2.9× |
| eager loading (20 posts) | 1006 req/s, p99 96 ms, 2.9 cores | 802 req/s, p99 63 ms, 3.6 cores | 315 req/s, p99 171 ms, 2.4 cores | 3843 req/s, p99 29 ms, 3.0 cores | 7050 req/s, p99 8.7 ms, 2.8 cores | 1.3× |
