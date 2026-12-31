
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 146193 req/s, p99 928 µs, 1.0 cores | 40804 req/s, p99 1.9 ms, 1.0 cores | 27289 req/s, p99 2.6 ms, 1.0 cores | 2239 req/s, p99 34 ms, 1.0 cores | 812 req/s, p99 88 ms, 1.0 cores | 41431 req/s, p99 2.4 ms, 1.0 cores | 100706 req/s, p99 919 µs, 1.0 cores | 18.2× |
| JSON + one query | 53086 req/s, p99 1.8 ms, 1.0 cores | 24816 req/s, p99 2.9 ms, 1.0 cores | 17278 req/s, p99 4.0 ms, 1.0 cores | 1523 req/s, p99 47 ms, 1.0 cores | 454 req/s, p99 150 ms, 1.0 cores | 17133 req/s, p99 4.9 ms, 1.0 cores | 47681 req/s, p99 1.5 ms, 1.0 cores | 16.3× |
| validation + insert | 16092 req/s, p99 14 ms, 0.7 cores | 11564 req/s, p99 16 ms, 0.9 cores | 9608 req/s, p99 16 ms, 0.9 cores | 992 req/s, p99 75 ms, 1.0 cores | 366 req/s, p99 186 ms, 1.0 cores | 6957 req/s, p99 272 ms, 0.9 cores | 12835 req/s, p99 22 ms, 1.0 cores | 11.7× |
| eager loading (20 posts) | 3002 req/s, p99 39 ms, 1.0 cores | 2892 req/s, p99 22 ms, 1.0 cores | 1610 req/s, p99 44 ms, 1.0 cores | 292 req/s, p99 224 ms, 1.0 cores | 197 req/s, p99 341 ms, 1.0 cores | 1650 req/s, p99 1177 ms, 1.0 cores | 1764 req/s, p99 49 ms, 1.0 cores | 9.9× |
| rate limited route | 99240 req/s, p99 1.0 ms, 1.0 cores | 33479 req/s, p99 2.2 ms, 1.0 cores | 24451 req/s, p99 2.9 ms, 1.0 cores | 1712 req/s, p99 43 ms, 1.0 cores | 703 req/s, p99 100 ms, 1.0 cores | 32896 req/s, p99 3.1 ms, 1.0 cores | 70940 req/s, p99 1.0 ms, 1.0 cores | 19.6× |
| token + rate limit + cache | 24727 req/s, p99 4.1 ms, 1.0 cores | 15023 req/s, p99 4.7 ms, 1.0 cores | – | 936 req/s, p99 74 ms, 1.0 cores | 361 req/s, p99 188 ms, 1.0 cores | 10387 req/s, p99 138 ms, 1.0 cores | 26818 req/s, p99 2.6 ms, 1.0 cores | 16.1× |
| login (bcrypt) | 18 req/s, p99 3475 ms, 1.0 cores | 18 req/s, p99 3476 ms, 1.0 cores | 18 req/s, p99 3494 ms, 1.0 cores | 18 req/s, p99 3536 ms, 1.0 cores | 18 req/s, p99 3626 ms, 1.0 cores | 17 req/s, p99 4208 ms, 1.0 cores | 19 req/s, p99 3399 ms, 1.0 cores | 1.0× |
