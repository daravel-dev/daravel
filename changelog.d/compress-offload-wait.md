### Added

- `HTTP_COMPRESS_OFFLOAD_WAIT` (2 seconds) and `CompressResponseMiddleware(offloadWait:)`: how long a body of 1 MiB or more waits for a worker isolate to compress it, the start of a new worker included. With the default, unbounded queue it waited for as long as the workers stayed busy, outside the route's timeout, and was held in memory all that time (#998).

### Changed

- A task of `Concurrency.run` or `runBytes` that waits for a worker when its `CancellationToken` is cancelled fails with `OperationCancelledException` at once and leaves the queue; it failed only when a worker came free, and took a place of `Concurrency.maxQueue` until then (#998).

### Upgrade notes

- Breaking: `CompressResponseMiddleware` sends a body of 1 MiB or more uncompressed when no worker isolate took it within 2 seconds, or when a bounded `Concurrency.maxQueue` refuses it; the first waited without end, the second was compressed on the event loop. Compressing there makes every other request wait: 50 bodies of 1 MiB that gave up together held the event loop for 1.4 seconds. `HTTP_COMPRESS_OFFLOAD_WAIT` sets the wait. A pool that was shut down or lost its worker still leaves the body to the event loop (#998).
- Breaking: the `timeout` of `Concurrency.run` and `HASH_QUEUE_TIMEOUT` cover the start of a worker isolate too. A hash whose isolate does not start in that time (30 seconds by default) is answered `503`, as one that waits for a busy isolate is; it waited without end. A value of a few milliseconds can now refuse the first hashes of a process; `HASH_QUEUE_TIMEOUT=0` still waits for an isolate it starts, and refuses at once when all are busy (#998).

### Fixed

- `CompressResponseMiddleware` kept only the first `Vary` line of a response that had several: `Vary: Origin` and `Vary: Cookie` became `Vary: Origin, Accept-Encoding`, so a shared cache could give one user's answer to another. Every line is kept now, `Vary: *` is left alone, and a field that only contains the name (`X-Accept-Encoding`) no longer counts as `Accept-Encoding` (#998).
- A response that `CompressResponseMiddleware` compressed lost `Response.exception`, so a middleware around it did not see what an error page was rendered from (#998).
