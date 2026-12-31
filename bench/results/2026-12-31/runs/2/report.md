
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 27914 req/s, p99 4.1 ms, 1.0 cores | 9634 req/s, p99 8.3 ms, 1.1 cores | 6434 req/s, p99 12 ms, 1.1 cores | 858 req/s, p99 92 ms, 1.2 cores | – | 10521 req/s, p99 11 ms, 1.0 cores | 17322 req/s, p99 5.0 ms, 1.0 cores | 11.2× |
| JSON + one query | 14170 req/s, p99 6.6 ms, 1.0 cores | 5600 req/s, p99 15 ms, 1.1 cores | 4375 req/s, p99 18 ms, 1.1 cores | 663 req/s, p99 108 ms, 1.2 cores | – | 4472 req/s, p99 20 ms, 1.0 cores | 7386 req/s, p99 13 ms, 1.3 cores | 8.4× |
| validation + insert | 6547 req/s, p99 22 ms, 0.8 cores | 3543 req/s, p99 29 ms, 1.0 cores | 1496 req/s, p99 223 ms, 0.5 cores | 479 req/s, p99 160 ms, 1.1 cores | – | 2556 req/s, p99 711 ms, 0.9 cores | 2280 req/s, p99 83 ms, 1.3 cores | 7.4× |
| eager loading (20 posts) | 1541 req/s, p99 50 ms, 1.0 cores | 1274 req/s, p99 57 ms, 1.0 cores | 752 req/s, p99 100 ms, 1.0 cores | 147 req/s, p99 452 ms, 1.1 cores | – | 769 req/s, p99 2548 ms, 1.0 cores | 1422 req/s, p99 52 ms, 1.6 cores | 8.7× |
| rate limited route | 24001 req/s, p99 4.5 ms, 1.0 cores | 7890 req/s, p99 9.9 ms, 1.1 cores | 5983 req/s, p99 12 ms, 1.1 cores | 695 req/s, p99 109 ms, 1.2 cores | – | 8470 req/s, p99 11 ms, 1.0 cores | 12801 req/s, p99 6.1 ms, 1.0 cores | 11.4× |
| token + rate limit + cache | 8223 req/s, p99 10 ms, 1.0 cores | 3918 req/s, p99 20 ms, 1.1 cores | – | 434 req/s, p99 192 ms, 1.1 cores | – | 3022 req/s, p99 475 ms, 1.0 cores | 4552 req/s, p99 18 ms, 1.3 cores | 9.0× |
| login (bcrypt) | 35 req/s, p99 1903 ms, 1.9 cores | 35 req/s, p99 1917 ms, 1.9 cores | 37 req/s, p99 1947 ms, 2.0 cores | 20 req/s, p99 3270 ms, 1.0 cores | – | 17 req/s, p99 4712 ms, 1.0 cores | 32 req/s, p99 2768 ms, 2.0 cores | 1.8× |

### 2 workers

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 28246 req/s, p99 5.5 ms, 1.7 cores | 13586 req/s, p99 7.1 ms, 2.0 cores | 9168 req/s, p99 9.7 ms, 1.9 cores | 1261 req/s, p99 65 ms, 1.9 cores | 573 req/s, p99 155 ms, 2.0 cores | 14925 req/s, p99 25 ms, 1.9 cores | 23687 req/s, p99 4.5 ms, 1.9 cores | 10.8× |
| JSON + one query | 17799 req/s, p99 5.9 ms, 1.9 cores | 9310 req/s, p99 11 ms, 2.0 cores | 6643 req/s, p99 12 ms, 1.9 cores | 994 req/s, p99 74 ms, 2.0 cores | 391 req/s, p99 207 ms, 2.0 cores | 7276 req/s, p99 52 ms, 2.0 cores | 12107 req/s, p99 9.7 ms, 2.0 cores | 9.4× |
| validation + insert | 4624 req/s, p99 30 ms, 0.9 cores | 3077 req/s, p99 29 ms, 1.1 cores | 2680 req/s, p99 43 ms, 1.1 cores | 700 req/s, p99 115 ms, 1.9 cores | 300 req/s, p99 244 ms, 1.8 cores | 2742 req/s, p99 80 ms, 1.4 cores | 2607 req/s, p99 77 ms, 1.4 cores | 4.4× |
| eager loading (20 posts) | 2393 req/s, p99 39 ms, 1.9 cores | 2089 req/s, p99 42 ms, 2.0 cores | 1134 req/s, p99 67 ms, 1.9 cores | 233 req/s, p99 328 ms, 2.0 cores | 162 req/s, p99 507 ms, 2.0 cores | 1230 req/s, p99 151 ms, 1.9 cores | 1496 req/s, p99 54 ms, 2.0 cores | 9.0× |
| rate limited route | 24477 req/s, p99 6.5 ms, 1.8 cores | 13976 req/s, p99 8.2 ms, 1.9 cores | 9713 req/s, p99 12 ms, 1.9 cores | 995 req/s, p99 82 ms, 2.0 cores | 526 req/s, p99 161 ms, 2.0 cores | 12341 req/s, p99 32 ms, 1.9 cores | 17393 req/s, p99 8.8 ms, 2.0 cores | 14.0× |
| token + rate limit + cache | 9822 req/s, p99 13 ms, 1.8 cores | 6252 req/s, p99 18 ms, 1.9 cores | – | 667 req/s, p99 108 ms, 2.0 cores | 312 req/s, p99 232 ms, 2.0 cores | 4738 req/s, p99 92 ms, 2.0 cores | 7860 req/s, p99 16 ms, 2.0 cores | 9.4× |
| login (bcrypt) | 37 req/s, p99 2114 ms, 2.0 cores | 36 req/s, p99 2015 ms, 2.0 cores | 36 req/s, p99 2226 ms, 2.0 cores | 35 req/s, p99 1887 ms, 2.0 cores | 34 req/s, p99 1999 ms, 2.0 cores | 32 req/s, p99 2761 ms, 2.0 cores | 32 req/s, p99 2339 ms, 2.0 cores | 1.0× |
