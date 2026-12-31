
### 1 worker, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 10338 req/s, p99 10.0 ms, 0.7 cores | 4425 req/s, p99 18 ms, 1.0 cores | 2633 req/s, p99 31 ms, 1.0 cores | 357 req/s, p99 199 ms, 0.7 cores | – | 4865 req/s, p99 49 ms, 1.0 cores | 6890 req/s, p99 12 ms, 1.0 cores | 12.4× |
| validation + insert | 1327 req/s, p99 61 ms, 0.5 cores | 1303 req/s, p99 61 ms, 0.6 cores | 811 req/s, p99 94 ms, 0.7 cores | 193 req/s, p99 342 ms, 0.6 cores | – | 1816 req/s, p99 141 ms, 0.9 cores | 2320 req/s, p99 32 ms, 0.7 cores | 6.8× |
| eager loading (20 posts) | 1334 req/s, p99 61 ms, 0.9 cores | 880 req/s, p99 85 ms, 1.0 cores | 347 req/s, p99 197 ms, 1.0 cores | 93 req/s, p99 713 ms, 0.7 cores | – | 684 req/s, p99 236 ms, 0.9 cores | 792 req/s, p99 109 ms, 0.6 cores | 9.5× |

### 2 workers, 64 connections

| Scenario | Daravel, native engine | Daravel, dart:io | Daravel 1.27.15 | Laravel Octane | Laravel classic | Laravel Go | Laravel Rust | Daravel ÷ Octane |
| :-- | --: | --: | --: | --: | --: | --: | --: | --: |
| JSON + one query | 9707 req/s, p99 13 ms, 0.8 cores | 5015 req/s, p99 20 ms, 1.3 cores | 3211 req/s, p99 27 ms, 1.4 cores | 581 req/s, p99 173 ms, 1.3 cores | 162 req/s, p99 424 ms, 1.0 cores | 5734 req/s, p99 41 ms, 1.4 cores | 7209 req/s, p99 13 ms, 1.3 cores | 8.6× |
| validation + insert | 2281 req/s, p99 34 ms, 0.7 cores | 2130 req/s, p99 38 ms, 0.9 cores | 1195 req/s, p99 63 ms, 1.1 cores | 330 req/s, p99 209 ms, 1.0 cores | 140 req/s, p99 477 ms, 1.0 cores | 1870 req/s, p99 135 ms, 1.1 cores | 2285 req/s, p99 39 ms, 0.9 cores | 6.5× |
| eager loading (20 posts) | 1456 req/s, p99 71 ms, 1.1 cores | 1071 req/s, p99 77 ms, 1.3 cores | 447 req/s, p99 171 ms, 1.5 cores | 160 req/s, p99 414 ms, 1.4 cores | 93 req/s, p99 712 ms, 1.3 cores | 955 req/s, p99 163 ms, 1.5 cores | 1574 req/s, p99 50 ms, 1.3 cores | 6.7× |
