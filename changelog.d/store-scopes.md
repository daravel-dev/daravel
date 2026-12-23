### Added

- `MachineCacheStore`: a cache store of your own that writes to the disk implements it, as the `file` store does, to say that the processes of one machine share its values and locks. It has no members of its own.

### Changed

- With `APP_PROCESSES` above 1 or `APP_CLUSTERED=true` the server asks a cache store for its scope and that of its locks, not for its name, and so do `dartisan doctor`, `schedule:interrupt`, `down`, `up` and the warnings about unique-job locks, maintenance mode and idempotent routes. A store that `CacheManager.extend` adds under a built-in name is no longer refused when every server shares it.
- Sessions of the `cache` driver and MCP sessions in the `file` store, and other state that a `withIsolateState` check finds there, no longer bring the warning that each process of `APP_PROCESSES` keeps them for itself: the processes share the files.

### Fixed

- `CacheManager.extend` under a name whose store was built already takes effect: `Cache.store` went on with the old one. A boot with `QUEUE_CONNECTION=database` builds the store of `QUEUE_UNIQUE_LOCK_STORE` now, and one with `APP_MAINTENANCE_DRIVER=cache` that of the maintenance mode.
- A revoked JWT is known to every isolate also with a cache store of your own.

### Upgrade notes

- Breaking: a server with `APP_PROCESSES` above 1 or `APP_CLUSTERED=true` does not start when `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE` or `idempotent(store:)` names a cache store of your own (`withCacheStore`, `CacheManager.extend`), under any name, whose values or locks the processes or instances do not share: each process cached, counted and locked for itself. `APP_CLUSTERED=true` accepts `StateScope.cluster` alone, `APP_PROCESSES` also a store that implements `MachineCacheStore`. Name `database` or `redis`, or accept it with `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`. A store of your own that writes to the disk, or wraps the `file` store, says `StateScope.process` and is concerned too: add `MachineCacheStore` to what it implements. A production server with `APP_CLUSTERED` unset warns of such stores, and starts.
- Breaking: `QueueConfig.check` is gone. The application does this check once it has booted, when the store can be asked.
- `dartisan doctor` can fail in a pipeline where it passed: a cache store whose values or locks the processes or instances do not share is an error, as `serve` does not start with it (see the note above). With `APP_ENV=production` it warns when revoked JWTs or the answers of idempotent routes are in a store that ends with the process, and, with `QUEUE_CONNECTION=database`, when unique-job locks are in a store that is not `StateScope.cluster`, which `queue:work` cannot release.
