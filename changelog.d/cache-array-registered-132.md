### Fixed

- `CACHE_STORE=array` uses a store the application registered under that name (`withCacheStore('array', ...)`), as `Cache.store('array')` did; without one it is the memory store, as before. The warnings about a store kept in each isolate now name `CACHE_STORE=array`, as `.env` does, and not `CACHE_STORE=memory`.
