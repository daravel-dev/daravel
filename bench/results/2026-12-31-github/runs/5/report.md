
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 146500 req/s, p99 969 µs, 1.0 cores | 40733 req/s, p99 1.9 ms, 1.0 cores | 27310 req/s, p99 2.6 ms, 1.0 cores | 2236 req/s, p99 34 ms, 1.0 cores | 812 req/s, p99 88 ms, 1.0 cores | 41565 req/s, p99 2.4 ms, 1.0 cores | 100072 req/s, p99 962 µs, 1.0 cores | 18.2× |
| JSON + one query | 53053 req/s, p99 1.8 ms, 1.0 cores | 24796 req/s, p99 2.9 ms, 1.0 cores | 17274 req/s, p99 4.0 ms, 1.0 cores | 1520 req/s, p99 47 ms, 1.0 cores | 454 req/s, p99 151 ms, 1.0 cores | 17151 req/s, p99 4.9 ms, 1.0 cores | 47708 req/s, p99 1.4 ms, 1.0 cores | 16.3× |
| validation + insert | 16078 req/s, p99 14 ms, 0.7 cores | 11546 req/s, p99 15 ms, 0.9 cores | 9632 req/s, p99 16 ms, 0.9 cores | 978 req/s, p99 120 ms, 1.0 cores | 370 req/s, p99 183 ms, 1.0 cores | 6987 req/s, p99 262 ms, 0.9 cores | 13151 req/s, p99 22 ms, 1.0 cores | 11.8× |
| eager loading (20 posts) | 2991 req/s, p99 39 ms, 1.0 cores | 2905 req/s, p99 22 ms, 1.0 cores | 1609 req/s, p99 43 ms, 1.0 cores | 291 req/s, p99 225 ms, 1.0 cores | 197 req/s, p99 342 ms, 1.0 cores | 1653 req/s, p99 1213 ms, 1.0 cores | 1764 req/s, p99 48 ms, 1.0 cores | 10.0× |
| rate limited route | 98589 req/s, p99 1.0 ms, 1.0 cores | 33420 req/s, p99 2.2 ms, 1.0 cores | 24513 req/s, p99 2.9 ms, 1.0 cores | 1704 req/s, p99 43 ms, 1.0 cores | 701 req/s, p99 101 ms, 1.0 cores | 33061 req/s, p99 3.0 ms, 1.0 cores | 70931 req/s, p99 1.0 ms, 1.0 cores | 19.6× |
| token + rate limit + cache | 24783 req/s, p99 4.1 ms, 1.0 cores | 15044 req/s, p99 4.7 ms, 1.0 cores | – | 934 req/s, p99 74 ms, 1.0 cores | 360 req/s, p99 187 ms, 1.0 cores | 10390 req/s, p99 137 ms, 1.0 cores | 26864 req/s, p99 2.6 ms, 1.0 cores | 16.1× |
| login (bcrypt) | 18 req/s, p99 3475 ms, 1.0 cores | 18 req/s, p99 3479 ms, 1.0 cores | 18 req/s, p99 3495 ms, 1.0 cores | 18 req/s, p99 3534 ms, 1.0 cores | 18 req/s, p99 3627 ms, 1.0 cores | 17 req/s, p99 4240 ms, 1.0 cores | 19 req/s, p99 3489 ms, 1.0 cores | 1.0× |
