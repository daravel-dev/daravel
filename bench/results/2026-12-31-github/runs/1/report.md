
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 146879 req/s, p99 936 µs, 1.0 cores | 40818 req/s, p99 1.9 ms, 1.0 cores | 27377 req/s, p99 2.6 ms, 1.0 cores | 2220 req/s, p99 34 ms, 1.0 cores | 812 req/s, p99 89 ms, 1.0 cores | 41608 req/s, p99 2.4 ms, 1.0 cores | 100880 req/s, p99 978 µs, 1.0 cores | 18.4× |
| JSON + one query | 52985 req/s, p99 1.8 ms, 1.0 cores | 24774 req/s, p99 3.0 ms, 1.0 cores | 17311 req/s, p99 4.0 ms, 1.0 cores | 1519 req/s, p99 48 ms, 1.0 cores | 453 req/s, p99 151 ms, 1.0 cores | 17135 req/s, p99 4.9 ms, 1.0 cores | 47748 req/s, p99 1.5 ms, 1.0 cores | 16.3× |
| validation + insert | 16122 req/s, p99 13 ms, 0.7 cores | 11528 req/s, p99 16 ms, 0.9 cores | 9478 req/s, p99 17 ms, 0.9 cores | 985 req/s, p99 76 ms, 1.0 cores | 366 req/s, p99 185 ms, 1.0 cores | 6903 req/s, p99 274 ms, 0.9 cores | 12986 req/s, p99 22 ms, 1.0 cores | 11.7× |
| eager loading (20 posts) | 2835 req/s, p99 42 ms, 1.0 cores | 2876 req/s, p99 23 ms, 1.0 cores | 1606 req/s, p99 44 ms, 1.0 cores | 292 req/s, p99 225 ms, 1.0 cores | 197 req/s, p99 345 ms, 1.0 cores | 1640 req/s, p99 1215 ms, 1.0 cores | 1709 req/s, p99 50 ms, 1.0 cores | 9.8× |
| rate limited route | 97577 req/s, p99 1.0 ms, 1.0 cores | 33433 req/s, p99 2.2 ms, 1.0 cores | 24574 req/s, p99 2.8 ms, 1.0 cores | 1712 req/s, p99 43 ms, 1.0 cores | 701 req/s, p99 101 ms, 1.0 cores | 33136 req/s, p99 3.0 ms, 1.0 cores | 71122 req/s, p99 1.1 ms, 1.0 cores | 19.5× |
| token + rate limit + cache | 24375 req/s, p99 4.2 ms, 1.0 cores | 14970 req/s, p99 4.8 ms, 1.0 cores | – | 932 req/s, p99 74 ms, 1.0 cores | 360 req/s, p99 188 ms, 1.0 cores | 10357 req/s, p99 140 ms, 1.0 cores | 26684 req/s, p99 2.6 ms, 1.0 cores | 16.1× |
| login (bcrypt) | 18 req/s, p99 3474 ms, 1.0 cores | 18 req/s, p99 3476 ms, 1.0 cores | 18 req/s, p99 3495 ms, 1.0 cores | 18 req/s, p99 3552 ms, 1.0 cores | 18 req/s, p99 3647 ms, 1.0 cores | 17 req/s, p99 4347 ms, 1.0 cores | 19 req/s, p99 3554 ms, 1.0 cores | 1.0× |
