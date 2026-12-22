### Added

- `StrictReadCacheStore` (`getStrict`, `manyStrict`), implemented by the Redis and `tiered` stores and by tagged ones: reads that throw when the store cannot be read, where `get` and `many` take that for a miss. A store that does not implement it is read with `get`, so stores of other packages keep working. `ServiceUnavailableHttpException` takes the `cause`, which the log names and the response does not.

### Upgrade notes

- While the store of the JWT denylist cannot be read (Redis, the database or the coordinator is down or does not answer), every request that carries a valid JWT gets 503. Requests without a token go on.
- A cache store of your own that wraps a Redis store must implement `StrictReadCacheStore` and pass `getStrict` and `manyStrict` on, or the denylist reads an outage of Redis as a missing key.
- New public name, the same as in 1.30: `StrictReadCacheStore`.

### Fixed

- The JWT denylist reads its store strictly: an outage of the store is a 503 now, not a missing key.
