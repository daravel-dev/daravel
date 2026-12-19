
### 1 worker

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 16197 req/s, p99 3.8 ms, 1.1 cores | 1835 req/s, p99 28 ms, 1.6 cores | – | 29758 req/s, p99 2.8 ms, 1.0 cores | 58071 req/s, p99 1.6 ms, 1.0 cores | 8.8× |
| JSON + one query | 8118 req/s, p99 6.7 ms, 1.1 cores | 1272 req/s, p99 39 ms, 1.5 cores | – | 8245 req/s, p99 7.4 ms, 1.0 cores | 32895 req/s, p99 2.2 ms, 1.6 cores | 6.4× |
| validation + insert | 4406 req/s, p99 26 ms, 1.1 cores | 799 req/s, p99 67 ms, 1.3 cores | – | 3901 req/s, p99 230 ms, 1.0 cores | 6890 req/s, p99 38 ms, 1.4 cores | 5.5× |
| eager loading (20 posts) | 1349 req/s, p99 42 ms, 1.1 cores | 252 req/s, p99 194 ms, 1.1 cores | – | 1430 req/s, p99 799 ms, 1.0 cores | 1975 req/s, p99 27 ms, 2.7 cores | 5.4× |
| rate limited route | 15039 req/s, p99 3.7 ms, 1.1 cores | 1397 req/s, p99 36 ms, 1.5 cores | – | 22881 req/s, p99 3.6 ms, 1.0 cores | 44227 req/s, p99 1.8 ms, 1.0 cores | 10.8× |
| token + rate limit + cache | 4710 req/s, p99 11 ms, 1.1 cores | 761 req/s, p99 71 ms, 1.3 cores | – | 5638 req/s, p99 10 ms, 1.0 cores | 17360 req/s, p99 3.4 ms, 1.7 cores | 6.2× |
| login (bcrypt) | 80 req/s, p99 988 ms, 4.0 cores | 20 req/s, p99 2449 ms, 1.0 cores | – | 18 req/s, p99 3677 ms, 1.0 cores | 68 req/s, p99 831 ms, 4.0 cores | 4.0× |

### 4 workers

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 46986 req/s, p99 4.0 ms, 3.2 cores | 5297 req/s, p99 15 ms, 3.8 cores | 2158 req/s, p99 32 ms, 4.0 cores | 72835 req/s, p99 3.3 ms, 3.3 cores | 169431 req/s, p99 887 µs, 3.4 cores | 8.9× |
| JSON + one query | 27425 req/s, p99 4.3 ms, 3.7 cores | 3894 req/s, p99 17 ms, 3.9 cores | 1368 req/s, p99 45 ms, 4.0 cores | 27698 req/s, p99 15 ms, 3.6 cores | 61548 req/s, p99 1.8 ms, 3.8 cores | 7.0× |
| validation + insert | 3319 req/s, p99 99 ms, 1.5 cores | 2417 req/s, p99 26 ms, 3.6 cores | 1091 req/s, p99 58 ms, 3.9 cores | 6565 req/s, p99 39 ms, 2.1 cores | 8278 req/s, p99 24 ms, 1.9 cores | 1.4× |
| eager loading (20 posts) | 3875 req/s, p99 25 ms, 3.6 cores | 906 req/s, p99 57 ms, 4.0 cores | 594 req/s, p99 92 ms, 4.0 cores | 4137 req/s, p99 25 ms, 3.7 cores | 1618 req/s, p99 35 ms, 3.7 cores | 4.3× |
| rate limited route | 39778 req/s, p99 4.2 ms, 2.9 cores | 4140 req/s, p99 19 ms, 3.9 cores | 1904 req/s, p99 35 ms, 4.0 cores | 59909 req/s, p99 4.2 ms, 3.5 cores | 120516 req/s, p99 1.7 ms, 3.6 cores | 9.6× |
| token + rate limit + cache | 13833 req/s, p99 9.1 ms, 3.3 cores | 2499 req/s, p99 23 ms, 4.0 cores | 1072 req/s, p99 54 ms, 4.0 cores | 17606 req/s, p99 19 ms, 3.7 cores | 32283 req/s, p99 3.3 ms, 3.8 cores | 5.5× |
| login (bcrypt) | 80 req/s, p99 1015 ms, 4.0 cores | 78 req/s, p99 651 ms, 4.0 cores | 75 req/s, p99 680 ms, 4.0 cores | 70 req/s, p99 1032 ms, 4.0 cores | 68 req/s, p99 935 ms, 4.0 cores | 1.0× |
