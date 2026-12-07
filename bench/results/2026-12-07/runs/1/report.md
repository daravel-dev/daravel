
### 1 worker

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 16238 req/s, p99 3.9 ms, 1.1 cores | 1813 req/s, p99 29 ms, 1.6 cores | – | 30675 req/s, p99 2.9 ms, 1.0 cores | 58255 req/s, p99 1.6 ms, 1.0 cores | 9.0× |
| JSON + one query | 7908 req/s, p99 7.0 ms, 1.1 cores | 1262 req/s, p99 40 ms, 1.5 cores | – | 8326 req/s, p99 7.5 ms, 1.0 cores | 32128 req/s, p99 2.2 ms, 1.6 cores | 6.3× |
| validation + insert | 4373 req/s, p99 28 ms, 1.1 cores | 795 req/s, p99 67 ms, 1.3 cores | – | 3910 req/s, p99 236 ms, 1.0 cores | 7195 req/s, p99 37 ms, 1.4 cores | 5.5× |
| eager loading (20 posts) | 1349 req/s, p99 42 ms, 1.1 cores | 252 req/s, p99 193 ms, 1.1 cores | – | 1424 req/s, p99 805 ms, 1.0 cores | 1979 req/s, p99 27 ms, 2.8 cores | 5.4× |
| rate limited route | 14969 req/s, p99 4.0 ms, 1.1 cores | 1381 req/s, p99 36 ms, 1.5 cores | – | 22823 req/s, p99 3.5 ms, 1.0 cores | 43775 req/s, p99 1.8 ms, 1.0 cores | 10.8× |
| token + rate limit + cache | 4684 req/s, p99 11 ms, 1.1 cores | 760 req/s, p99 71 ms, 1.3 cores | – | 5641 req/s, p99 11 ms, 1.0 cores | 17248 req/s, p99 3.4 ms, 1.7 cores | 6.2× |
| login (bcrypt) | 80 req/s, p99 916 ms, 4.0 cores | 20 req/s, p99 2450 ms, 1.0 cores | – | 18 req/s, p99 3720 ms, 1.0 cores | 68 req/s, p99 1074 ms, 4.0 cores | 4.0× |

### 4 workers

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 48318 req/s, p99 3.8 ms, 3.2 cores | 5238 req/s, p99 16 ms, 3.8 cores | 2136 req/s, p99 33 ms, 4.0 cores | 72078 req/s, p99 3.3 ms, 3.3 cores | 174946 req/s, p99 808 µs, 3.5 cores | 9.2× |
| JSON + one query | 27346 req/s, p99 4.5 ms, 3.6 cores | 3894 req/s, p99 17 ms, 3.9 cores | 1365 req/s, p99 45 ms, 4.0 cores | 27380 req/s, p99 16 ms, 3.6 cores | 61900 req/s, p99 1.8 ms, 3.6 cores | 7.0× |
| validation + insert | 3374 req/s, p99 91 ms, 1.5 cores | 2422 req/s, p99 26 ms, 3.6 cores | 1090 req/s, p99 58 ms, 3.9 cores | 6602 req/s, p99 39 ms, 2.1 cores | 8284 req/s, p99 24 ms, 1.9 cores | 1.4× |
| eager loading (20 posts) | 3887 req/s, p99 25 ms, 3.6 cores | 910 req/s, p99 56 ms, 4.0 cores | 591 req/s, p99 92 ms, 4.0 cores | 4122 req/s, p99 26 ms, 3.7 cores | 1557 req/s, p99 36 ms, 3.7 cores | 4.3× |
| rate limited route | 39762 req/s, p99 4.0 ms, 2.9 cores | 4150 req/s, p99 17 ms, 3.9 cores | 1892 req/s, p99 35 ms, 4.0 cores | 60709 req/s, p99 4.0 ms, 3.5 cores | 118908 req/s, p99 1.7 ms, 3.6 cores | 9.6× |
| token + rate limit + cache | 13450 req/s, p99 8.8 ms, 3.2 cores | 2499 req/s, p99 24 ms, 4.0 cores | 1065 req/s, p99 56 ms, 4.0 cores | 17626 req/s, p99 18 ms, 3.7 cores | 31592 req/s, p99 3.4 ms, 3.8 cores | 5.4× |
| login (bcrypt) | 80 req/s, p99 1107 ms, 4.0 cores | 78 req/s, p99 657 ms, 4.0 cores | 75 req/s, p99 687 ms, 4.0 cores | 70 req/s, p99 1074 ms, 4.0 cores | 68 req/s, p99 823 ms, 4.0 cores | 1.0× |
