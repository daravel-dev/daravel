### Fixed

- `CACHE_LIMITER=array` and `QUEUE_UNIQUE_LOCK_STORE=array` are the `memory` store by its other name, and `APP_PROCESSES` above 1 now refuses them as it refuses `memory`. With `QUEUE_CONNECTION=database` the check of the configuration warns about the second as it does about `memory`. A cache store of your own (`withCacheStore`) that has the name of a built-in one is no longer refused by `APP_PROCESSES` and `APP_CLUSTERED` when every server shares it. `CACHE_STORE=array` is the built-in `memory` store, whatever store has that name.

### Upgrade notes

- Breaking: a server with `APP_PROCESSES` above 1 and `CACHE_LIMITER=array` or `QUEUE_UNIQUE_LOCK_STORE=array` does not start: each process counted and locked for itself. Name `database` or `redis`, or accept it with `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`.
