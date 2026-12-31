
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 26531 req/s, p99 3.4 ms, 0.4 cores | 9925 req/s, p99 7.7 ms, 0.6 cores | 6021 req/s, p99 16 ms, 0.7 cores | 1097 req/s, p99 63 ms, 0.9 cores | 194 req/s, p99 351 ms, 0.5 cores | 14070 req/s, p99 11 ms, 0.8 cores | 26754 req/s, p99 3.3 ms, 0.6 cores | 9.0× |
| validation + insert | 6499 req/s, p99 10 ms, 0.5 cores | 5034 req/s, p99 14 ms, 0.6 cores | 2770 req/s, p99 25 ms, 0.7 cores | 707 req/s, p99 96 ms, 0.8 cores | 171 req/s, p99 391 ms, 0.5 cores | 4354 req/s, p99 57 ms, 0.6 cores | 5563 req/s, p99 12 ms, 0.5 cores | 7.1× |
| eager loading (20 posts) | 2499 req/s, p99 31 ms, 0.7 cores | 1740 req/s, p99 44 ms, 0.7 cores | 648 req/s, p99 149 ms, 0.8 cores | 256 req/s, p99 256 ms, 0.9 cores | 111 req/s, p99 597 ms, 0.6 cores | 1738 req/s, p99 303 ms, 0.8 cores | 1212 req/s, p99 69 ms, 0.3 cores | 6.8× |
