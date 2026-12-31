
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 146585 req/s, p99 978 µs, 1.0 cores | 40802 req/s, p99 1.9 ms, 1.0 cores | 27299 req/s, p99 2.6 ms, 1.0 cores | 2244 req/s, p99 33 ms, 1.0 cores | 811 req/s, p99 88 ms, 1.0 cores | 41491 req/s, p99 2.4 ms, 1.0 cores | 100206 req/s, p99 927 µs, 1.0 cores | 18.2× |
| JSON + one query | 52696 req/s, p99 1.9 ms, 1.0 cores | 24877 req/s, p99 2.9 ms, 1.0 cores | 17296 req/s, p99 4.0 ms, 1.0 cores | 1526 req/s, p99 47 ms, 1.0 cores | 454 req/s, p99 150 ms, 1.0 cores | 17122 req/s, p99 4.9 ms, 1.0 cores | 47579 req/s, p99 1.4 ms, 1.0 cores | 16.3× |
| validation + insert | 16223 req/s, p99 13 ms, 0.7 cores | 11768 req/s, p99 15 ms, 0.9 cores | 9551 req/s, p99 17 ms, 0.9 cores | 996 req/s, p99 76 ms, 1.0 cores | 368 req/s, p99 185 ms, 1.0 cores | 6902 req/s, p99 277 ms, 0.9 cores | 13056 req/s, p99 22 ms, 1.0 cores | 11.8× |
| eager loading (20 posts) | 3001 req/s, p99 39 ms, 1.0 cores | 2894 req/s, p99 22 ms, 1.0 cores | 1608 req/s, p99 42 ms, 1.0 cores | 292 req/s, p99 224 ms, 1.0 cores | 197 req/s, p99 343 ms, 1.0 cores | 1643 req/s, p99 1182 ms, 1.0 cores | 1753 req/s, p99 49 ms, 1.0 cores | 9.9× |
| rate limited route | 98652 req/s, p99 1.0 ms, 1.0 cores | 33688 req/s, p99 2.2 ms, 1.0 cores | 24428 req/s, p99 2.8 ms, 1.0 cores | 1707 req/s, p99 43 ms, 1.0 cores | 701 req/s, p99 101 ms, 1.0 cores | 33106 req/s, p99 3.0 ms, 1.0 cores | 70818 req/s, p99 1.0 ms, 1.0 cores | 19.7× |
| token + rate limit + cache | 24811 req/s, p99 4.1 ms, 1.0 cores | 15065 req/s, p99 4.6 ms, 1.0 cores | – | 937 req/s, p99 74 ms, 1.0 cores | 359 req/s, p99 188 ms, 1.0 cores | 10371 req/s, p99 139 ms, 1.0 cores | 26710 req/s, p99 2.6 ms, 1.0 cores | 16.1× |
| login (bcrypt) | 18 req/s, p99 3475 ms, 1.0 cores | 18 req/s, p99 3488 ms, 1.0 cores | 18 req/s, p99 3498 ms, 1.0 cores | 18 req/s, p99 3538 ms, 1.0 cores | 18 req/s, p99 3617 ms, 1.0 cores | 17 req/s, p99 4260 ms, 1.0 cores | 19 req/s, p99 3411 ms, 1.0 cores | 1.0× |
