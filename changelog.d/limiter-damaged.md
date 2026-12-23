### Changed

- `WindowCounterStore.currentWindow` of the `database` (PostgreSQL, MySQL, MariaDB) and `redis` stores throws a `DamagedCacheEntryException` when what is under the key is no number; it answered 0 hits. A store of your own whose `hitWindow` fails on such an entry should throw it as well.

### Fixed

- `RateLimiter.tooManyAttempts`, `attempts`, `remaining` and `availableIn` with `CACHE_LIMITER=database` or `redis`: a counter that is there and is no number (a value of another program under its key) is read where `attempt` and the `throttle` middleware count such a key, on this server, until the entry ends. It was read as no attempts at all. A `CacheRateLimitStore` with `failClosed: true` throws, as while its store cannot be read.
- `CACHE_LIMITER=database` on SQLite: a counter that is no number starts over with a window of the limit. It kept the end of the entry it was found in, which can be years away.
- `CACHE_LIMITER=redis`: a counter such as `100.0` or `1e3`, which Redis cannot count in, is counted on this server like any other that is no number. It refused every attempt while the entry was there.
