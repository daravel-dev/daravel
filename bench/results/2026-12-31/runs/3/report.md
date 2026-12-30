
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 27142 req/s, p99 4.1 ms, 1.0 cores | 9041 req/s, p99 8.6 ms, 1.1 cores | 6366 req/s, p99 12 ms, 1.1 cores | 800 req/s, p99 88 ms, 1.2 cores | – | 10626 req/s, p99 10 ms, 1.0 cores | 17671 req/s, p99 4.7 ms, 1.0 cores | 11.3× |
| JSON + one query | 14134 req/s, p99 6.2 ms, 1.0 cores | 5960 req/s, p99 13 ms, 1.1 cores | 4118 req/s, p99 20 ms, 1.1 cores | 615 req/s, p99 108 ms, 1.2 cores | – | 4565 req/s, p99 19 ms, 1.0 cores | 7911 req/s, p99 9.8 ms, 1.3 cores | 9.7× |
| validation + insert | 6410 req/s, p99 21 ms, 0.9 cores | 3360 req/s, p99 33 ms, 1.0 cores | 2944 req/s, p99 33 ms, 1.0 cores | 443 req/s, p99 156 ms, 1.1 cores | – | 2519 req/s, p99 728 ms, 0.9 cores | 2339 req/s, p99 80 ms, 1.2 cores | 7.6× |
| eager loading (20 posts) | 1502 req/s, p99 55 ms, 1.0 cores | 1273 req/s, p99 58 ms, 1.0 cores | 735 req/s, p99 109 ms, 1.0 cores | 148 req/s, p99 456 ms, 1.1 cores | – | 756 req/s, p99 2315 ms, 1.0 cores | 1496 req/s, p99 50 ms, 1.7 cores | 8.6× |
| rate limited route | 24243 req/s, p99 4.4 ms, 1.0 cores | 8001 req/s, p99 9.5 ms, 1.1 cores | 5827 req/s, p99 12 ms, 1.1 cores | 681 req/s, p99 109 ms, 1.2 cores | – | 8527 req/s, p99 12 ms, 1.0 cores | 12772 req/s, p99 6.0 ms, 1.0 cores | 11.7× |
| token + rate limit + cache | 8395 req/s, p99 10 ms, 1.0 cores | 4049 req/s, p99 18 ms, 1.1 cores | – | 439 req/s, p99 157 ms, 1.1 cores | – | 3074 req/s, p99 468 ms, 1.0 cores | 4458 req/s, p99 18 ms, 1.3 cores | 9.2× |
| login (bcrypt) | 35 req/s, p99 1872 ms, 1.9 cores | 36 req/s, p99 1841 ms, 1.9 cores | 36 req/s, p99 1970 ms, 2.0 cores | 19 req/s, p99 3511 ms, 1.0 cores | – | 17 req/s, p99 5339 ms, 1.0 cores | 32 req/s, p99 2498 ms, 2.0 cores | 1.9× |

### 2 workers

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 30111 req/s, p99 4.7 ms, 1.6 cores | 13895 req/s, p99 6.9 ms, 2.0 cores | 9104 req/s, p99 9.9 ms, 1.9 cores | 1268 req/s, p99 65 ms, 1.9 cores | 600 req/s, p99 124 ms, 2.0 cores | 14964 req/s, p99 26 ms, 1.9 cores | 23768 req/s, p99 4.5 ms, 1.9 cores | 11.0× |
| JSON + one query | 18017 req/s, p99 5.8 ms, 1.9 cores | 9252 req/s, p99 9.0 ms, 2.0 cores | 6626 req/s, p99 12 ms, 1.9 cores | 1007 req/s, p99 71 ms, 2.0 cores | 388 req/s, p99 213 ms, 2.0 cores | 7161 req/s, p99 60 ms, 2.0 cores | 12379 req/s, p99 9.5 ms, 2.0 cores | 9.2× |
| validation + insert | 5005 req/s, p99 32 ms, 0.9 cores | 3027 req/s, p99 31 ms, 1.1 cores | 2706 req/s, p99 42 ms, 1.1 cores | 716 req/s, p99 118 ms, 1.9 cores | 300 req/s, p99 238 ms, 1.8 cores | 2568 req/s, p99 84 ms, 1.4 cores | 2602 req/s, p99 79 ms, 1.4 cores | 4.2× |
| eager loading (20 posts) | 2395 req/s, p99 40 ms, 1.9 cores | 2045 req/s, p99 40 ms, 2.0 cores | 1151 req/s, p99 65 ms, 1.9 cores | 224 req/s, p99 406 ms, 2.0 cores | 160 req/s, p99 558 ms, 2.0 cores | 1235 req/s, p99 144 ms, 1.9 cores | 1524 req/s, p99 57 ms, 2.0 cores | 9.1× |
| rate limited route | 25323 req/s, p99 6.3 ms, 1.8 cores | 14083 req/s, p99 8.3 ms, 1.9 cores | 9933 req/s, p99 11 ms, 1.9 cores | 1033 req/s, p99 75 ms, 2.0 cores | 516 req/s, p99 181 ms, 2.0 cores | 12338 req/s, p99 33 ms, 1.9 cores | 18396 req/s, p99 8.2 ms, 2.0 cores | 13.6× |
| token + rate limit + cache | 9922 req/s, p99 12 ms, 1.8 cores | 6571 req/s, p99 15 ms, 1.9 cores | – | 664 req/s, p99 117 ms, 2.0 cores | 314 req/s, p99 222 ms, 2.0 cores | 4634 req/s, p99 97 ms, 2.0 cores | 7732 req/s, p99 16 ms, 2.0 cores | 9.9× |
| login (bcrypt) | 36 req/s, p99 2034 ms, 2.0 cores | 36 req/s, p99 2223 ms, 2.0 cores | 35 req/s, p99 2147 ms, 2.0 cores | 36 req/s, p99 1825 ms, 2.0 cores | 34 req/s, p99 1907 ms, 2.0 cores | 33 req/s, p99 2859 ms, 2.0 cores | 31 req/s, p99 3155 ms, 2.0 cores | 1.0× |
