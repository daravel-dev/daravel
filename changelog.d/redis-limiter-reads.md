### Fixed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with `CACHE_LIMITER=redis` or `tiered` ended in a 500 while Redis was down; the request is answered with 503 and `Retry-After`, as for the rest of the cache.
