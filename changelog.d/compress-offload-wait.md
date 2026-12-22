### Added

- `HTTP_COMPRESS_OFFLOAD_WAIT` (2 seconds) and `CompressResponseMiddleware(offloadWait:)`: how long a body of 1 MiB or more waits for a free worker isolate to compress it. With the default, unbounded queue it waited for as long as the workers stayed busy, outside the route's timeout, and was held in memory all that time (#998).

### Upgrade notes

- `CompressResponseMiddleware` sends a body of 1 MiB or more uncompressed when no worker isolate was free for 2 seconds, or when a bounded `Concurrency.maxQueue` refuses it; the first waited without end, the second was compressed on the event loop. Compressing there makes every other request wait: 50 bodies of 1 MiB that gave up together held the event loop for 1.4 seconds. `HTTP_COMPRESS_OFFLOAD_WAIT` sets the wait. A pool that was shut down or lost its worker still leaves the body to the event loop (#998).
