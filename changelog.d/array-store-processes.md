### Fixed

- `CACHE_LIMITER=array` and `QUEUE_UNIQUE_LOCK_STORE=array` are the `memory` store by its other name, and `APP_PROCESSES` above 1 now refuses them as it refuses `memory`. A cache store of your own called `array` (`withCacheStore`) is no longer taken for it by `APP_CLUSTERED`.

### Upgrade notes

- Breaking: a server with `APP_PROCESSES` above 1 and `CACHE_LIMITER=array` or `QUEUE_UNIQUE_LOCK_STORE=array` does not start: each process counted and locked for itself. Name `database` or `redis`, or accept it with `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`.
