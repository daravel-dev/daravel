
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 26834 req/s, p99 4.2 ms, 1.0 cores | 9174 req/s, p99 9.0 ms, 1.1 cores | 6200 req/s, p99 12 ms, 1.1 cores | 806 req/s, p99 89 ms, 1.2 cores | – | 10071 req/s, p99 12 ms, 1.0 cores | 17344 req/s, p99 4.9 ms, 1.0 cores | 11.4× |
| JSON + one query | 13562 req/s, p99 6.6 ms, 1.0 cores | 5861 req/s, p99 13 ms, 1.1 cores | 4208 req/s, p99 18 ms, 1.1 cores | 570 req/s, p99 121 ms, 1.2 cores | – | 4233 req/s, p99 21 ms, 1.0 cores | 7338 req/s, p99 14 ms, 1.3 cores | 10.3× |
| validation + insert | 6254 req/s, p99 22 ms, 0.9 cores | 3344 req/s, p99 31 ms, 1.0 cores | 2783 req/s, p99 37 ms, 1.0 cores | 452 req/s, p99 169 ms, 1.1 cores | – | 2429 req/s, p99 724 ms, 0.9 cores | 2259 req/s, p99 82 ms, 1.3 cores | 7.4× |
| eager loading (20 posts) | 1460 req/s, p99 54 ms, 1.0 cores | 1150 req/s, p99 61 ms, 1.0 cores | 718 req/s, p99 100 ms, 1.0 cores | 139 req/s, p99 496 ms, 1.1 cores | – | 724 req/s, p99 2369 ms, 1.0 cores | 1358 req/s, p99 57 ms, 1.6 cores | 8.3× |
| rate limited route | 22837 req/s, p99 4.6 ms, 1.0 cores | 7503 req/s, p99 10 ms, 1.1 cores | 5798 req/s, p99 13 ms, 1.1 cores | 665 req/s, p99 114 ms, 1.2 cores | – | 8560 req/s, p99 11 ms, 1.0 cores | 11872 req/s, p99 7.0 ms, 1.0 cores | 11.3× |
| token + rate limit + cache | 7925 req/s, p99 10 ms, 1.0 cores | 3619 req/s, p99 21 ms, 1.1 cores | – | 357 req/s, p99 256 ms, 1.1 cores | – | 2901 req/s, p99 492 ms, 1.0 cores | 4290 req/s, p99 19 ms, 1.3 cores | 10.1× |
| login (bcrypt) | 34 req/s, p99 1956 ms, 1.9 cores | 35 req/s, p99 1886 ms, 2.0 cores | 35 req/s, p99 1939 ms, 2.0 cores | 18 req/s, p99 3681 ms, 1.0 cores | – | 17 req/s, p99 4931 ms, 1.0 cores | 30 req/s, p99 2441 ms, 2.0 cores | 1.9× |

### 2 workers

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 28428 req/s, p99 5.6 ms, 1.6 cores | 13184 req/s, p99 7.6 ms, 1.9 cores | 8519 req/s, p99 11 ms, 1.9 cores | 1227 req/s, p99 70 ms, 1.9 cores | 558 req/s, p99 137 ms, 2.0 cores | 14455 req/s, p99 25 ms, 1.9 cores | 20684 req/s, p99 5.2 ms, 1.9 cores | 10.7× |
| JSON + one query | 17302 req/s, p99 6.1 ms, 1.9 cores | 9093 req/s, p99 11 ms, 2.0 cores | 6439 req/s, p99 13 ms, 1.9 cores | 947 req/s, p99 78 ms, 2.0 cores | 371 req/s, p99 207 ms, 2.0 cores | 6861 req/s, p99 57 ms, 2.0 cores | 10373 req/s, p99 12 ms, 2.0 cores | 9.6× |
| validation + insert | 4452 req/s, p99 30 ms, 0.9 cores | 2920 req/s, p99 37 ms, 1.1 cores | 2546 req/s, p99 35 ms, 1.1 cores | 673 req/s, p99 114 ms, 1.9 cores | 282 req/s, p99 256 ms, 1.8 cores | 2523 req/s, p99 90 ms, 1.5 cores | 2667 req/s, p99 77 ms, 1.4 cores | 4.3× |
| eager loading (20 posts) | 2204 req/s, p99 46 ms, 1.9 cores | 1971 req/s, p99 44 ms, 2.0 cores | 1103 req/s, p99 71 ms, 1.9 cores | 219 req/s, p99 325 ms, 2.0 cores | 153 req/s, p99 543 ms, 2.0 cores | 1184 req/s, p99 140 ms, 1.9 cores | 1439 req/s, p99 57 ms, 2.0 cores | 9.0× |
| rate limited route | 23395 req/s, p99 7.1 ms, 1.8 cores | 13366 req/s, p99 9.4 ms, 1.9 cores | 9349 req/s, p99 13 ms, 2.0 cores | 942 req/s, p99 83 ms, 2.0 cores | 492 req/s, p99 165 ms, 2.0 cores | 12248 req/s, p99 32 ms, 2.0 cores | 16955 req/s, p99 9.0 ms, 2.0 cores | 14.2× |
| token + rate limit + cache | 9518 req/s, p99 12 ms, 1.9 cores | 6249 req/s, p99 16 ms, 1.9 cores | – | 624 req/s, p99 120 ms, 2.0 cores | 283 req/s, p99 284 ms, 2.0 cores | 4537 req/s, p99 100 ms, 2.0 cores | 7499 req/s, p99 16 ms, 2.0 cores | 10.0× |
| login (bcrypt) | 35 req/s, p99 1880 ms, 2.0 cores | 35 req/s, p99 2809 ms, 2.0 cores | 35 req/s, p99 2644 ms, 2.0 cores | 34 req/s, p99 1934 ms, 2.0 cores | 32 req/s, p99 2051 ms, 2.0 cores | 31 req/s, p99 2939 ms, 2.0 cores | 31 req/s, p99 2397 ms, 2.0 cores | 1.0× |
