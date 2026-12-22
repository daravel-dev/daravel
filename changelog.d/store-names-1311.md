### Changed

- With `APP_PROCESSES` above 1 the server warns when a cache store of your own (`withCacheStore`) called `file` keeps its state in each isolate and `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE` or `idempotent(store:)` names it: each process then caches, counts and locks for itself. It starts as before.

### Fixed

- A cache store of your own called `memory` that every server shares is no longer refused by `APP_PROCESSES` and `APP_CLUSTERED` where `array`, its other name, is written: in `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE` and `idempotent(store:)`.
- With `QUEUE_CONNECTION=database`, a `QUEUE_UNIQUE_LOCK_STORE` that names a store of your own with the name of a built-in one no longer brings the warning that `queue:work` cannot release its locks when every server shares that store.
