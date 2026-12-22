### Added

- `StrictReadCacheStore` (`getStrict`, `manyStrict`), implemented by the Redis, `tiered` and `file` stores and by tagged ones, and `CacheRepository.getStrict` and `manyStrict`: reads that throw when the store cannot be read, where `get` and `many` take that for a miss. A store that does not implement it is read with `get`, so stores of other packages keep working. `ServiceUnavailableHttpException` takes the `cause`, which the log names and the response does not.

### Upgrade notes

- While the store of the JWT denylist cannot be read (Redis, the database or the coordinator is down or does not answer), a request with a valid JWT gets 503 where its user is asked for (behind `auth`, by `request.user()`, or by a `throttle` limit without a key of its own): with Redis or the `file` store it was served without the check, with the other stores it was a 500. Requests without a token, and routes that never ask for the user, go on.
- A cache store of your own that wraps a Redis or `file` store must implement `StrictReadCacheStore` and pass `getStrict` and `manyStrict` on; read through its `get`, an outage still looks like a missing key, and a revoked JWT is admitted during it.
- New public names: `StrictReadCacheStore`.

### Fixed

- Security: a revoked JWT was accepted while Redis was down (`CACHE_STORE=redis` or `tiered`): the denylist read a lost connection as "not revoked". The `file` store did the same with a file it could not read. The guard now answers 503 until the store can be read again; not 401, on which clients would throw good tokens away.
