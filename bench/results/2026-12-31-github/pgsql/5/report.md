
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 27023 req/s, p99 3.2 ms, 0.5 cores | 10046 req/s, p99 7.4 ms, 0.6 cores | 6085 req/s, p99 12 ms, 0.7 cores | 1097 req/s, p99 64 ms, 0.9 cores | 200 req/s, p99 329 ms, 0.5 cores | 14358 req/s, p99 9.5 ms, 0.8 cores | 26871 req/s, p99 3.4 ms, 0.7 cores | 9.2× |
| validation + insert | 6261 req/s, p99 16 ms, 0.5 cores | 4991 req/s, p99 14 ms, 0.6 cores | 2673 req/s, p99 40 ms, 0.6 cores | 709 req/s, p99 96 ms, 0.8 cores | 181 req/s, p99 363 ms, 0.5 cores | 4417 req/s, p99 54 ms, 0.6 cores | 5502 req/s, p99 12 ms, 0.5 cores | 7.0× |
| eager loading (20 posts) | 2499 req/s, p99 32 ms, 0.7 cores | 1742 req/s, p99 44 ms, 0.7 cores | 652 req/s, p99 114 ms, 0.8 cores | 255 req/s, p99 330 ms, 0.9 cores | 114 req/s, p99 573 ms, 0.6 cores | 1756 req/s, p99 355 ms, 0.8 cores | 1221 req/s, p99 69 ms, 0.3 cores | 6.8× |
