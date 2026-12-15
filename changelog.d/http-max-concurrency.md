### Added

- `HTTP_MAX_CONCURRENCY` (`serve --max-concurrency`, `ServeOptions.maxConcurrency`): one worker runs the handlers of at most that many requests at once and the others wait their turn in the order they arrived, so a worker with many connections no longer keeps the data of every request alive at once. In the Chirper read test on one core, a worker with 400 connections answered 2 086 and 2 052 requests a second with `16`, against 1 334 and 1 314 without, with a p99 of 205 ms against 366 ms (Deployment guide, "Handler concurrency"). Off unless set.

### Upgrade notes

- New public names: `ServeOptions.maxConcurrency` (also an argument of `ServeOptions.fromEnv` and `Application.serveWith`) and `ServerEngine.waitingRequests`. Nothing changes for an application that does not set `HTTP_MAX_CONCURRENCY`. With it, `ServerEngine.queueDelay` also counts how long the first request in line has waited for a handler, so `HTTP_MAX_QUEUE_DELAY` refuses new requests while that is over its limit.
