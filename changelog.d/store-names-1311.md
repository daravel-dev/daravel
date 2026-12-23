### Changed

- With `APP_PROCESSES` above 1 the server warns when a cache store of your own (`withCacheStore`) called `file` keeps its state in each isolate and `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE` or `idempotent(store:)` names it: each process then caches, counts and locks for itself. It starts as before.

### Fixed

- With `QUEUE_CONNECTION=database`, a `QUEUE_UNIQUE_LOCK_STORE` that names a store of your own with the name of a built-in one no longer brings the warning that `queue:work` cannot release its locks when every server shares that store.
