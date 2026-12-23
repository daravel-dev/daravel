### Added

- `CounterForgettingCacheStore`: a cache store that counts rate limits apart from its values deletes a count with `forgetCounter`. `TieredStore` is one.

### Changed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` do not throw while the store of the limits cannot be reached (the coordinator, or the store of `CACHE_LIMITER`): they read what the server counted by itself, as `attempt` does, so a login that asks before it counts goes on and is stopped at its limit. A store with `failClosed: true` still throws.
- `RateLimiter.clear` does not throw while the store of the limits cannot be reached, so a successful login does not fail there. It clears what the server counted by itself and logs the warning of the limiter; the count in the store stays until its window ends. A store with `failClosed: true` still throws.

### Upgrade notes

- Breaking: with `CACHE_LIMITER=database`, `RateLimiter.attempt` throws an error of the database that ends the `DB.transaction` it is called in, on the same connection, also with `failClosed: true`: on PostgreSQL every error of a query, on MySQL and MariaDB a deadlock or a lock timeout, on SQLite a database that is locked or an error at which it rolls back. `tooManyAttempts`, `attempts`, `remaining`, `availableIn` and `clear` go on throwing those. `attempt` counted by itself and left PostgreSQL with a transaction that refuses every later query (`25P02`), so that `attempts:` did not try again after a deadlock. After any other error the limiter counts by itself there too. Count before the transaction, or, on PostgreSQL, catch the error around a `DB.transaction` of its own.
- `package:daravel/daravel.dart` exports `CounterForgettingCacheStore`. An application with a class of that name hides it in the import. A cache store of your own that counts rate limits apart from its values should implement it.
- An application that refuses a request because `RateLimiter.tooManyAttempts` or another of these reads throws during an outage no longer gets that error, and the limit is counted per server meanwhile. To refuse instead, use `attempt` with `failClosed: true`, or a limit with `failsClosed()`.

### Fixed

- `RateLimiter.clear` with `CACHE_LIMITER=tiered` clears the count. It left it until the window ended, also after a successful login.
