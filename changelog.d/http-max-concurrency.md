### Added

- `HTTP_MAX_CONCURRENCY` (`serve --max-concurrency`, `ServeOptions.maxConcurrency`): one worker runs the handlers of at most that many requests at once and the others wait their turn in the order they arrived, so a worker with many connections no longer keeps the data of every request alive at once. In the Chirper read test on one core, a worker with 400 connections answered 2 058 to 2 066 requests a second with `16`, against 1 321 to 1 328 without, with a p99 of 207 to 209 ms against 362 to 365 ms (Deployment guide, "Handler concurrency"). Off unless set.

### Upgrade notes

- New public names: `ServeOptions.maxConcurrency` (also an argument of `ServeOptions.fromEnv` and `Application.serveWith`) and `ServerEngine.waitingRequests`. Nothing changes for an application that does not set `HTTP_MAX_CONCURRENCY`. With it, `ServerEngine.queueDelay` also counts how long the first request in line has waited for a handler, so `HTTP_MAX_QUEUE_DELAY` refuses new requests while that is over its limit.
