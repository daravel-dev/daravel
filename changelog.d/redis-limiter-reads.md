### Fixed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with `CACHE_LIMITER=redis` or `tiered` throw a `RedisConnectionException` while Redis is down, as the rest of the cache does; it was a `ParallelWaitError` around two of them, which no `on RedisConnectionException` caught.
