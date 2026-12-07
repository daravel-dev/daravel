
### 1 worker

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 16209 req/s, p99 3.8 ms, 1.2 cores | 1836 req/s, p99 28 ms, 1.6 cores | – | 30541 req/s, p99 3.0 ms, 1.0 cores | 57828 req/s, p99 1.7 ms, 1.0 cores | 8.8× |
| JSON + one query | 8129 req/s, p99 6.5 ms, 1.1 cores | 1300 req/s, p99 38 ms, 1.5 cores | – | 8256 req/s, p99 7.5 ms, 1.0 cores | 33023 req/s, p99 2.2 ms, 1.6 cores | 6.3× |
| validation + insert | 4436 req/s, p99 29 ms, 1.1 cores | 802 req/s, p99 67 ms, 1.3 cores | – | 3882 req/s, p99 232 ms, 1.0 cores | 6866 req/s, p99 38 ms, 1.4 cores | 5.5× |
| eager loading (20 posts) | 1366 req/s, p99 42 ms, 1.1 cores | 252 req/s, p99 193 ms, 1.2 cores | – | 1421 req/s, p99 803 ms, 1.0 cores | 1979 req/s, p99 27 ms, 2.7 cores | 5.4× |
| rate limited route | 14872 req/s, p99 4.0 ms, 1.1 cores | 1405 req/s, p99 36 ms, 1.5 cores | – | 22940 req/s, p99 3.5 ms, 1.0 cores | 43451 req/s, p99 1.8 ms, 1.0 cores | 10.6× |
| token + rate limit + cache | 4681 req/s, p99 11 ms, 1.1 cores | 767 req/s, p99 69 ms, 1.3 cores | – | 5630 req/s, p99 10 ms, 1.0 cores | 17430 req/s, p99 3.4 ms, 1.7 cores | 6.1× |
| login (bcrypt) | 80 req/s, p99 1120 ms, 4.0 cores | 20 req/s, p99 2461 ms, 1.0 cores | – | 18 req/s, p99 3633 ms, 1.0 cores | 68 req/s, p99 1228 ms, 4.0 cores | 4.0× |

### 4 workers

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 47914 req/s, p99 3.9 ms, 3.2 cores | 5315 req/s, p99 15 ms, 3.9 cores | 2130 req/s, p99 34 ms, 4.0 cores | 72233 req/s, p99 3.3 ms, 3.3 cores | 172661 req/s, p99 831 µs, 3.5 cores | 9.0× |
| JSON + one query | 28255 req/s, p99 3.2 ms, 3.8 cores | 3898 req/s, p99 18 ms, 3.9 cores | 1359 req/s, p99 45 ms, 4.0 cores | 28091 req/s, p99 14 ms, 3.7 cores | 62292 req/s, p99 1.8 ms, 3.7 cores | 7.2× |
| validation + insert | 3482 req/s, p99 96 ms, 1.4 cores | 2412 req/s, p99 26 ms, 3.6 cores | 1080 req/s, p99 58 ms, 3.9 cores | 6542 req/s, p99 39 ms, 2.1 cores | 8204 req/s, p99 25 ms, 1.9 cores | 1.4× |
| eager loading (20 posts) | 3945 req/s, p99 25 ms, 3.6 cores | 908 req/s, p99 56 ms, 4.0 cores | 592 req/s, p99 92 ms, 4.0 cores | 4147 req/s, p99 25 ms, 3.7 cores | 1640 req/s, p99 34 ms, 3.7 cores | 4.3× |
| rate limited route | 40402 req/s, p99 3.9 ms, 2.9 cores | 4166 req/s, p99 17 ms, 3.9 cores | 1906 req/s, p99 36 ms, 4.0 cores | 59990 req/s, p99 4.0 ms, 3.5 cores | 123648 req/s, p99 1.6 ms, 3.7 cores | 9.7× |
| token + rate limit + cache | 13363 req/s, p99 11 ms, 3.1 cores | 2507 req/s, p99 24 ms, 4.0 cores | 1064 req/s, p99 54 ms, 4.0 cores | 17707 req/s, p99 18 ms, 3.7 cores | 31706 req/s, p99 3.4 ms, 3.8 cores | 5.3× |
| login (bcrypt) | 80 req/s, p99 1019 ms, 4.0 cores | 78 req/s, p99 649 ms, 4.0 cores | 75 req/s, p99 692 ms, 4.0 cores | 70 req/s, p99 1317 ms, 4.0 cores | 69 req/s, p99 851 ms, 4.0 cores | 1.0× |
