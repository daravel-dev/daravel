### Fixed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with `CACHE_LIMITER=database` or `redis`: a counter that is there and is no number (a value of another program under its key) is read where `attempt` and the `throttle` middleware count such a key, on this server, until the entry ends or `clear` removes it (SQLite starts the counter over in the entry itself). It was read as no attempts at all. A `CacheRateLimitStore` with `failClosed: true` throws, as while its store cannot be read.
