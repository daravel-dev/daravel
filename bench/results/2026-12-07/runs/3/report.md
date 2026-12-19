
### 1 worker

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 16503 req/s, p99 3.9 ms, 1.1 cores | 1834 req/s, p99 28 ms, 1.6 cores | – | 29987 req/s, p99 2.8 ms, 1.0 cores | 58218 req/s, p99 1.6 ms, 1.0 cores | 9.0× |
| JSON + one query | 8062 req/s, p99 7.1 ms, 1.1 cores | 1279 req/s, p99 39 ms, 1.5 cores | – | 8251 req/s, p99 7.5 ms, 1.0 cores | 34150 req/s, p99 2.1 ms, 1.5 cores | 6.3× |
| validation + insert | 4455 req/s, p99 25 ms, 1.1 cores | 798 req/s, p99 67 ms, 1.3 cores | – | 3925 req/s, p99 235 ms, 1.0 cores | 7116 req/s, p99 37 ms, 1.4 cores | 5.6× |
| eager loading (20 posts) | 1381 req/s, p99 41 ms, 1.1 cores | 251 req/s, p99 193 ms, 1.2 cores | – | 1437 req/s, p99 794 ms, 1.0 cores | 1979 req/s, p99 27 ms, 2.8 cores | 5.5× |
| rate limited route | 14942 req/s, p99 3.8 ms, 1.1 cores | 1397 req/s, p99 36 ms, 1.5 cores | – | 22989 req/s, p99 3.5 ms, 1.0 cores | 45593 req/s, p99 1.7 ms, 1.0 cores | 10.7× |
| token + rate limit + cache | 4614 req/s, p99 12 ms, 1.1 cores | 766 req/s, p99 69 ms, 1.3 cores | – | 5644 req/s, p99 11 ms, 1.0 cores | 17743 req/s, p99 3.4 ms, 1.7 cores | 6.0× |
| login (bcrypt) | 80 req/s, p99 1073 ms, 4.0 cores | 20 req/s, p99 2449 ms, 1.0 cores | – | 18 req/s, p99 3540 ms, 1.0 cores | 68 req/s, p99 812 ms, 4.0 cores | 4.0× |

### 4 workers

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 48030 req/s, p99 3.8 ms, 3.3 cores | 5186 req/s, p99 17 ms, 3.8 cores | 2154 req/s, p99 32 ms, 4.0 cores | 71696 req/s, p99 3.5 ms, 3.3 cores | 175484 req/s, p99 824 µs, 3.5 cores | 9.3× |
| JSON + one query | 26496 req/s, p99 4.5 ms, 3.6 cores | 3873 req/s, p99 17 ms, 3.9 cores | 1372 req/s, p99 45 ms, 4.0 cores | 27375 req/s, p99 16 ms, 3.6 cores | 62004 req/s, p99 1.8 ms, 3.6 cores | 6.8× |
| validation + insert | 3744 req/s, p99 89 ms, 1.4 cores | 2405 req/s, p99 26 ms, 3.6 cores | 1085 req/s, p99 59 ms, 3.9 cores | 6556 req/s, p99 39 ms, 2.1 cores | 8246 req/s, p99 24 ms, 1.9 cores | 1.6× |
| eager loading (20 posts) | 3907 req/s, p99 26 ms, 3.6 cores | 907 req/s, p99 57 ms, 4.0 cores | 596 req/s, p99 92 ms, 4.0 cores | 4108 req/s, p99 26 ms, 3.7 cores | 1597 req/s, p99 35 ms, 3.7 cores | 4.3× |
| rate limited route | 39985 req/s, p99 3.9 ms, 2.9 cores | 4106 req/s, p99 18 ms, 3.9 cores | 1896 req/s, p99 35 ms, 4.0 cores | 59662 req/s, p99 4.1 ms, 3.4 cores | 123083 req/s, p99 1.7 ms, 3.7 cores | 9.7× |
| token + rate limit + cache | 13825 req/s, p99 8.8 ms, 3.3 cores | 2490 req/s, p99 25 ms, 4.0 cores | 1065 req/s, p99 55 ms, 4.0 cores | 17635 req/s, p99 17 ms, 3.7 cores | 31904 req/s, p99 3.4 ms, 3.8 cores | 5.6× |
| login (bcrypt) | 80 req/s, p99 927 ms, 4.0 cores | 78 req/s, p99 636 ms, 4.0 cores | 75 req/s, p99 689 ms, 4.0 cores | 70 req/s, p99 1335 ms, 4.0 cores | 68 req/s, p99 956 ms, 4.0 cores | 1.0× |
