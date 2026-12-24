### Fixed

- A server whose coordinator has more to do than it can keep up with: a request that reads or writes the `process` cache and is refused, because the coordinator's queue is full, or gets no answer within a second, is answered with `503` and `Retry-After`. It was a `500`. `Cache.remember` and `Cache.flexible` compute the value in that case, as they do when Redis cannot be reached: possibly beside another caller, and stored only if the coordinator answers by then. The same holds for the locks of the `file` store, which the coordinator keeps.
- `/metrics` of a server with several isolates answers while the coordinator is saturated. The scrape sent the worker's own counts ahead in a call that a saturated coordinator refuses, and failed with a `500` when it was needed most. It now carries them in the call that asks for the others'.

### Upgrade notes

- Upgrading can change what an application sees: `CoordinatorTimeoutException` and `CoordinatorOverloaded` are `CacheUnreachableException`s too, so an `on CacheUnreachableException` and `e.unavailable` or `e.render` for it now get them. A call refused because the coordinator's queue is full throws `CoordinatorOverloaded`, a subtype of the `CoordinatorException` that it threw before.
