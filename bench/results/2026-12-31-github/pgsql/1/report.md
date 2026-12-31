
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 26771 req/s, p99 3.3 ms, 0.5 cores | 9966 req/s, p99 7.7 ms, 0.6 cores | 6051 req/s, p99 12 ms, 0.7 cores | 1093 req/s, p99 64 ms, 0.9 cores | 200 req/s, p99 329 ms, 0.5 cores | 14287 req/s, p99 9.8 ms, 0.8 cores | 26757 req/s, p99 3.6 ms, 0.6 cores | 9.1× |
| validation + insert | 6452 req/s, p99 10 ms, 0.5 cores | 4600 req/s, p99 15 ms, 0.5 cores | 2723 req/s, p99 26 ms, 0.6 cores | 710 req/s, p99 96 ms, 0.8 cores | 177 req/s, p99 435 ms, 0.5 cores | 4408 req/s, p99 54 ms, 0.6 cores | 5439 req/s, p99 15 ms, 0.5 cores | 6.5× |
| eager loading (20 posts) | 2496 req/s, p99 32 ms, 0.7 cores | 1757 req/s, p99 44 ms, 0.6 cores | 653 req/s, p99 123 ms, 0.8 cores | 255 req/s, p99 257 ms, 0.9 cores | 116 req/s, p99 560 ms, 0.6 cores | 922 req/s, p99 175 ms, 0.5 cores | 3217 req/s, p99 37 ms, 0.7 cores | 6.9× |
