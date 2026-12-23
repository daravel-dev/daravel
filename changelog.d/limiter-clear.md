### Added

- `CounterForgettingCacheStore`: a cache store that counts rate limits apart from its values deletes a count with `forgetCounter`. `TieredStore` is one.

### Upgrade notes

- `package:daravel/daravel.dart` exports `CounterForgettingCacheStore`. An application with a class of that name hides it in the import. A cache store of your own that counts rate limits apart from its values should implement it.

### Fixed

- `RateLimiter.clear` with `CACHE_LIMITER=tiered` clears the count. It left it until the window ended, also after a successful login.
- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with the default limiter (`CACHE_LIMITER` unset): while the coordinator does not answer in time they read what the isolate has counted, as `attempt` does. They threw a `CoordinatorTimeoutException`. With `ProcessRateLimitStore(failClosed: true)` they still throw.
