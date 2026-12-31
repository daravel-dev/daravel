
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 26738 req/s, p99 3.2 ms, 0.5 cores | 10064 req/s, p99 7.3 ms, 0.6 cores | 6034 req/s, p99 14 ms, 0.7 cores | 1097 req/s, p99 63 ms, 0.9 cores | 198 req/s, p99 382 ms, 0.5 cores | 14405 req/s, p99 8.6 ms, 0.8 cores | 26781 req/s, p99 3.4 ms, 0.6 cores | 9.2× |
| validation + insert | 6510 req/s, p99 10 ms, 0.5 cores | 5009 req/s, p99 14 ms, 0.6 cores | 2753 req/s, p99 25 ms, 0.6 cores | 705 req/s, p99 97 ms, 0.8 cores | 178 req/s, p99 423 ms, 0.5 cores | 4421 req/s, p99 54 ms, 0.6 cores | 5188 req/s, p99 13 ms, 0.5 cores | 7.1× |
| eager loading (20 posts) | 2484 req/s, p99 32 ms, 0.7 cores | 1740 req/s, p99 44 ms, 0.7 cores | 646 req/s, p99 106 ms, 0.8 cores | 256 req/s, p99 256 ms, 0.9 cores | 116 req/s, p99 573 ms, 0.6 cores | 926 req/s, p99 173 ms, 0.5 cores | 2423 req/s, p99 65 ms, 0.6 cores | 6.8× |
