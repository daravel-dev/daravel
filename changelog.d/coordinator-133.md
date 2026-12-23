### Fixed

- Rate limits of 32 attempts or more, with several isolates: a limit holds across the end of its window. A worker could spend hits it had leased before the end in the window after it, where nobody counted them: up to 15 for each worker, for 200 ms at most. A lease now ends with its window, also when its answer comes later.
- `limiter.clear` and `limiter.flush` while the same worker waits for a lease of the key: the hits of that lease are no longer spent next to the new count, and hits that a worker gives back after a clear are no longer taken off the new count.
- Rate limits counted by the server itself: a change of the system's clock neither ends a window nor makes it longer. A clock set back by an hour kept a client that had reached its limit out for that hour. `X-RateLimit-Reset` is the date that the clock showed when the window started.
- Locks on the `process` store: `acquire` and `refresh` no longer answer `true` when the answer took as long as the lock's `ttl`. The lock had run out by then and another owner could hold it.
- `Cache.flushLocks()` on the `process` store no longer releases a lock that was acquired after it. A saturated coordinator put it off and served the acquisition first.
- A read or a write of the `process` cache whose caller got a timeout is no longer done later. A saturated coordinator could write the value after the caller had released the lock around it, over the value of the next owner. `forget`, `flush` (also of tags) and revoked JWT ids are still done however late.
- The coordinator grants no lease of a rate limit to a worker that has stopped waiting for it after 50 ms: it did so for five seconds, only to get it back. A worker and the coordinator now read one deadline on one clock, which a change of the system's time does not move.
- Under calls to the `process` cache or presence channels that never pause, a saturated coordinator also deals with the broadcasts, metrics and reports it had put off: they get one place in 16. They waited until their callers gave up.
- A broadcast, metrics publish or report that timed out holds its place among the 16 that a worker may have unanswered until the coordinator has come to it. Before, each timeout let 16 more onto the queue of a coordinator that did not answer.
- What a worker isolate registered (presence members, subscriptions, reports) is forgotten when the supervisor kills it: because it did not get ready, or at a stop. `Supervisor.done` completes once such an isolate has ended, after two seconds at the latest when it stands in a native call. Nothing that a coordinator has put off is done after `Coordinator.close()`.

### Upgrade notes

- A write to the `process` cache (`put`, `add`, `increment`, `touch` and the like) that ends with a `CoordinatorTimeoutException` is not done. Before, the coordinator could still do it later. Code that caught the exception, or did not await the write, and counted on that has to try again. `Queue.pause` and `Queue.restart` are such writes when their cache store is `process`.
- `CoordinatorRequest.deadline` counts microseconds of `Timeline.now` instead of microseconds since the epoch. Only code that builds a `CoordinatorRequest` itself has to change; with the old value such a request does not expire.
