### Added

- `CounterForgettingCacheStore`: a cache store that counts rate limits apart from its values deletes a count with `forgetCounter`. `TieredStore` is one.

### Changed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with the default limiter (`CACHE_LIMITER` unset): while the coordinator does not answer in time they read what the isolate has counted, as `attempt` does. They threw a `CoordinatorTimeoutException`. With `ProcessRateLimitStore(failClosed: true)` they still throw.
- `RateLimiter.clear` does not throw while the store of the limits cannot be reached, so a successful login does not fail there. It clears what the server counted by itself and logs the warning of the limiter; the count in the store stays until its window ends. A store with `failClosed: true` still throws.

### Upgrade notes

- `package:daravel/daravel.dart` exports `CounterForgettingCacheStore`. An application with a class of that name hides it in the import. A cache store of your own that counts rate limits apart from its values should implement it.
- Code that catches the `CoordinatorException` of `RateLimiter.tooManyAttempts` to refuse a request while the coordinator does not answer no longer gets it. Use `attempt` with `failClosed: true`, or a limit with `failsClosed()`.

### Fixed

- `RateLimiter.clear` with `CACHE_LIMITER=tiered` clears the count. It left it until the window ended, also after a successful login.
