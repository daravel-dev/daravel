### Added

- `Session.isUnavailable`: whether the store of the sessions could not be read for this request, for a page that can do without its session.
- `CacheUnreachableException`: what a cache store throws when it cannot be reached; `RedisConnectionException` implements it. `Cache.remember` and `flexible` compute without a store that throws it, one of your own included.

### Upgrade notes

- Breaking: while the store of the `redis` or `cache` session driver cannot be read, a request that reads or changes its session gets 503. It ran as a guest's before: a `session.read` route answered as for a guest, and a route of the `web` group ran as one and then failed with a 500 when the session was saved, or replaced the stored session. A page that must answer without its session asks `request.session.isUnavailable` first.
- A `SessionHandler` of your own whose store can be gone should throw a `ServiceUnavailableHttpException` from `read` to get the same: pages that never touch the session are served, the others answer 503. Any other error fails the request with a 500, as before.

- `Cache.remember`, `rememberForever` and `flexible` no longer throw while Redis is down: they compute the value on every call, once at a time per isolate and without the lock across servers, so the database behind them gets that load. Code that relied on the exception to refuse work asks `Cache.lock`, which still throws.
- New public names: `CacheUnreachableException`.

### Fixed

- `Cache.remember`, `rememberForever` and `flexible` threw while Redis was down, though the guide promises that a read is a miss then: the lock, the write or its release failed. They now compute without the lock and without a write, and a store lost while they compute does not lose the value.
- On the `tiered` store, a read through `Cache.tags` threw while Redis was down, and a tag whose id could not be read was given a new one when the write after it got through, which forgot everything the tag held. Such a read is a miss now, and the tag keeps its id.
- A session that Redis (or the store of the `cache` driver) could not give was taken for an empty one: the request ran as a guest's, and when the store was back by its end, the empty session was saved over the real one and its user was logged out. Now nothing is written and no cookie is set, and a page of the `web` group that never touches the session is served during the outage; before, the save failed it with a 500.
