
### 1 worker

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 15976 req/s, p99 3.8 ms, 1.1 cores | 1839 req/s, p99 28 ms, 1.7 cores | – | 30145 req/s, p99 2.9 ms, 1.0 cores | 59423 req/s, p99 1.5 ms, 1.0 cores | 8.7× |
| JSON + one query | 7989 req/s, p99 6.4 ms, 1.1 cores | 1278 req/s, p99 39 ms, 1.5 cores | – | 8218 req/s, p99 7.4 ms, 1.0 cores | 33234 req/s, p99 2.1 ms, 1.6 cores | 6.3× |
| validation + insert | 4459 req/s, p99 26 ms, 1.1 cores | 794 req/s, p99 67 ms, 1.3 cores | – | 3883 req/s, p99 230 ms, 1.0 cores | 7193 req/s, p99 38 ms, 1.4 cores | 5.6× |
| eager loading (20 posts) | 1353 req/s, p99 44 ms, 1.1 cores | 251 req/s, p99 194 ms, 1.1 cores | – | 1431 req/s, p99 796 ms, 1.0 cores | 2013 req/s, p99 27 ms, 2.7 cores | 5.4× |
| rate limited route | 14874 req/s, p99 3.7 ms, 1.1 cores | 1399 req/s, p99 36 ms, 1.5 cores | – | 23045 req/s, p99 3.5 ms, 1.0 cores | 43515 req/s, p99 1.8 ms, 1.0 cores | 10.6× |
| token + rate limit + cache | 4675 req/s, p99 11 ms, 1.1 cores | 763 req/s, p99 71 ms, 1.3 cores | – | 5634 req/s, p99 11 ms, 1.0 cores | 17468 req/s, p99 3.4 ms, 1.7 cores | 6.1× |
| login (bcrypt) | 80 req/s, p99 1137 ms, 4.0 cores | 20 req/s, p99 2451 ms, 1.0 cores | – | 18 req/s, p99 3809 ms, 1.0 cores | 68 req/s, p99 947 ms, 4.0 cores | 4.0× |

### 4 workers

| Scenario | Daravel | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: |
| GET /ping | 46708 req/s, p99 4.2 ms, 3.1 cores | 5244 req/s, p99 16 ms, 3.8 cores | 2153 req/s, p99 33 ms, 4.0 cores | 71837 req/s, p99 3.4 ms, 3.3 cores | 174270 req/s, p99 845 µs, 3.5 cores | 8.9× |
| JSON + one query | 27468 req/s, p99 3.8 ms, 3.7 cores | 3872 req/s, p99 17 ms, 3.9 cores | 1371 req/s, p99 45 ms, 4.0 cores | 27417 req/s, p99 16 ms, 3.6 cores | 62434 req/s, p99 1.8 ms, 3.7 cores | 7.1× |
| validation + insert | 3129 req/s, p99 102 ms, 1.5 cores | 2408 req/s, p99 26 ms, 3.6 cores | 1098 req/s, p99 57 ms, 3.9 cores | 6598 req/s, p99 40 ms, 2.1 cores | 8245 req/s, p99 25 ms, 1.9 cores | 1.3× |
| eager loading (20 posts) | 3871 req/s, p99 26 ms, 3.6 cores | 910 req/s, p99 57 ms, 4.0 cores | 595 req/s, p99 92 ms, 4.0 cores | 4078 req/s, p99 26 ms, 3.7 cores | 1605 req/s, p99 35 ms, 3.7 cores | 4.3× |
| rate limited route | 40094 req/s, p99 3.8 ms, 3.0 cores | 4133 req/s, p99 17 ms, 3.9 cores | 1892 req/s, p99 35 ms, 4.0 cores | 59044 req/s, p99 4.2 ms, 3.4 cores | 124955 req/s, p99 1.7 ms, 3.7 cores | 9.7× |
| token + rate limit + cache | 13860 req/s, p99 7.2 ms, 3.3 cores | 2484 req/s, p99 24 ms, 4.0 cores | 1069 req/s, p99 54 ms, 4.0 cores | 17542 req/s, p99 18 ms, 3.7 cores | 32079 req/s, p99 3.4 ms, 3.8 cores | 5.6× |
| login (bcrypt) | 80 req/s, p99 1110 ms, 4.0 cores | 78 req/s, p99 649 ms, 4.0 cores | 75 req/s, p99 693 ms, 4.0 cores | 70 req/s, p99 1017 ms, 4.0 cores | 68 req/s, p99 890 ms, 4.0 cores | 1.0× |
