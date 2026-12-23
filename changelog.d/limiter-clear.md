### Added

- `CounterForgettingCacheStore`: a cache store that counts rate limits apart from its values deletes a count with `forgetCounter`. `TieredStore` is one.

### Changed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` do not throw while the store of the limits cannot be reached (the coordinator, or the store of `CACHE_LIMITER`): they read what the server counted by itself, as `attempt` does, so a login that asks before it counts goes on and is stopped at its limit. A store with `failClosed: true` still throws.
- `RateLimiter.clear` does not throw while the store of the limits cannot be reached, so a successful login does not fail there. It clears what the server counted by itself and logs the warning of the limiter; the count in the store stays until its window ends. A store with `failClosed: true` still throws.

### Upgrade notes

- `package:daravel/daravel.dart` exports `CounterForgettingCacheStore`. An application with a class of that name hides it in the import. A cache store of your own that counts rate limits apart from its values should implement it.
- An application that refuses a request because `RateLimiter.tooManyAttempts` or another of these reads throws during an outage no longer gets that error, and the limit is counted per server meanwhile. To refuse instead, use `attempt` with `failClosed: true`, or a limit with `failsClosed()`.

### Fixed

- `RateLimiter.clear` with `CACHE_LIMITER=tiered` clears the count. It left it until the window ended, also after a successful login.
