
### 1 worker

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| GET /ping | 145201 req/s, p99 973 µs, 1.0 cores | 40774 req/s, p99 1.9 ms, 1.0 cores | 27361 req/s, p99 2.6 ms, 1.0 cores | 2236 req/s, p99 33 ms, 1.0 cores | 813 req/s, p99 88 ms, 1.0 cores | 41558 req/s, p99 2.4 ms, 1.0 cores | 100466 req/s, p99 926 µs, 1.0 cores | 18.2× |
| JSON + one query | 53575 req/s, p99 1.8 ms, 1.0 cores | 24872 req/s, p99 2.9 ms, 1.0 cores | 17358 req/s, p99 4.0 ms, 1.0 cores | 1522 req/s, p99 47 ms, 1.0 cores | 424 req/s, p99 336 ms, 1.0 cores | 17106 req/s, p99 4.9 ms, 1.0 cores | 47721 req/s, p99 1.4 ms, 1.0 cores | 16.3× |
| validation + insert | 16069 req/s, p99 13 ms, 0.7 cores | 8507 req/s, p99 21 ms, 0.9 cores | 9580 req/s, p99 16 ms, 0.9 cores | 993 req/s, p99 76 ms, 1.0 cores | 368 req/s, p99 187 ms, 1.0 cores | 6951 req/s, p99 267 ms, 0.9 cores | 13087 req/s, p99 22 ms, 1.0 cores | 8.6× |
| eager loading (20 posts) | 2994 req/s, p99 39 ms, 1.0 cores | 2896 req/s, p99 22 ms, 1.0 cores | 1608 req/s, p99 46 ms, 1.0 cores | 292 req/s, p99 224 ms, 1.0 cores | 197 req/s, p99 342 ms, 1.0 cores | 1651 req/s, p99 1209 ms, 1.0 cores | 1772 req/s, p99 48 ms, 1.0 cores | 9.9× |
| rate limited route | 100495 req/s, p99 1.0 ms, 1.0 cores | 33711 req/s, p99 2.2 ms, 1.0 cores | 24592 req/s, p99 2.9 ms, 1.0 cores | 1717 req/s, p99 42 ms, 1.0 cores | 705 req/s, p99 100 ms, 1.0 cores | 33191 req/s, p99 3.0 ms, 1.0 cores | 70554 req/s, p99 1.1 ms, 1.0 cores | 19.6× |
| token + rate limit + cache | 24827 req/s, p99 4.0 ms, 1.0 cores | 15120 req/s, p99 4.6 ms, 1.0 cores | – | 937 req/s, p99 74 ms, 1.0 cores | 361 req/s, p99 187 ms, 1.0 cores | 10365 req/s, p99 134 ms, 1.0 cores | 26808 req/s, p99 2.6 ms, 1.0 cores | 16.1× |
| login (bcrypt) | 18 req/s, p99 3481 ms, 1.0 cores | 18 req/s, p99 3477 ms, 1.0 cores | 18 req/s, p99 3490 ms, 1.0 cores | 18 req/s, p99 3534 ms, 1.0 cores | 18 req/s, p99 3614 ms, 1.0 cores | 17 req/s, p99 4241 ms, 1.0 cores | 19 req/s, p99 3396 ms, 1.0 cores | 1.0× |
