| Scenario | Processes × iterations | Median | p99 | Throughput | RSS after boot | Peak RSS | Queries |
| :-- | --: | --: | --: | --: | --: | --: | --: |
| A | 3 × 20 | 4309 ms | 4740 ms | 0.23 uploads/s | 15 MiB | 223–225 MiB | 4 per upload |
| B | 3 × 4 | 14356 ms | 17904 ms | 0.45 uploads/s (batch of 8: median 17758 ms) | 14–15 MiB | 507–602 MiB | 4 per upload |
| B4 | 3 × 4 | 7533 ms | 9343 ms | 0.87 uploads/s (batch of 8: median 9169 ms) | 14–15 MiB | 702–733 MiB | 4 per upload |
| C | 3 × 20 | 297 ms | 339 ms | 3.40 uploads/s | 15 MiB | 256–257 MiB | 3 per upload |
| C1 | 3 × 1 | 238 ms | 257 ms | 4.13 uploads/s | 15 MiB | 174–175 MiB | 3 per upload |
| D | 3 × 200 | 1.04 ms | 1.65 ms | 929 pages/s | 49–50 MiB | 48 MiB | 22 per page |

| E: conversion | decode | resize | encode | sum | `convertImageSync` | decode share |
| :-- | --: | --: | --: | --: | --: | --: |
| thumb | 1180 ms | 13 ms | 3.16 ms | 1196 ms | 1236 ms | 99 % |
| w800 | 1179 ms | 99 ms | 21 ms | 1299 ms | 1330 ms | 91 % |
| w1600 | 1180 ms | 357 ms | 86 ms | 1623 ms | 1658 ms | 73 % |
| the set of three | 3538 ms | 469 ms | 110 ms | 4118 ms | 4224 ms | 86 % |

E: 3 processes × 10 iterations, medians; decodes per conversion set: 3; peak RSS 175–179 MiB (after reading the file: 22 MiB).

| F: libvips CLI (external) | Runs | Median | p99 | Peak RSS of one vips process |
| :-- | --: | --: | --: | --: |
| F-batch8-p2-c1 (--cpus=2 VIPS_CONCURRENCY=1 mode=thumbnail sets=8 parallel=2 runs=5 warmup=1) | 5 | 2791 ms | 2815 ms | 55 MiB |
| F-batch8-p2-default (--cpus=2 VIPS_CONCURRENCY=default mode=thumbnail sets=8 parallel=2 runs=5 warmup=1) | 5 | 5442 ms | 5570 ms | 223 MiB |
| F-batch8-p4-c1 (--cpus=4 VIPS_CONCURRENCY=1 mode=thumbnail sets=8 parallel=4 runs=5 warmup=1) | 5 | 1401 ms | 1414 ms | 55 MiB |
| F-resize-c1 (--cpus=1 VIPS_CONCURRENCY=1 mode=resize sets=1 parallel=1 runs=20 warmup=2) | 20 | 919 ms | 939 ms | 62 MiB |
| F-resize-default (--cpus=1 VIPS_CONCURRENCY=default mode=resize sets=1 parallel=1 runs=20 warmup=2) | 20 | 1643 ms | 1723 ms | 214 MiB |
| F-start (--cpus=1 VIPS_CONCURRENCY=default mode=start sets=1 parallel=1 runs=20 warmup=2) | 20 | 45 ms | 51 ms | 32 MiB |
| F-thumbnail-c1 (--cpus=1 VIPS_CONCURRENCY=1 mode=thumbnail sets=1 parallel=1 runs=20 warmup=2) | 20 | 700 ms | 706 ms | 55 MiB |
| F-thumbnail-default (--cpus=1 VIPS_CONCURRENCY=default mode=thumbnail sets=1 parallel=1 runs=20 warmup=2) | 20 | 1420 ms | 1509 ms | 195 MiB |
