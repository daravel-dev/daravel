### Fixed

- `Cache.flush()` and `dartisan cache:clear` on the `redis` and `tiered` stores keep the held locks also when locks and values share one database: in a Redis Cluster, or with `REDIS_CACHE_DB` equal to the lock connection's database. They were deleted with the values.
- `Cache.flushLocks()` and `dartisan cache:clear --locks` release the locks of the `redis` and `tiered` stores. They did nothing there, and the command reported the locks as cleared.
- `dartisan cache:clear --locks` on a store that cannot release its locks says so, clears nothing and exits with 1. `CacheRepository.supportsFlushingLocks` tells beforehand.

### Upgrade notes

- Breaking: where locks and values share one Redis database, `Cache.flush()` and `cache:clear` no longer release locks; use `Cache.flushLocks()` or `cache:clear --locks`. A lock whose owner reads like a cached value (a number, JSON) is stored there as `owner:<owner>`, so while servers of both versions run, an older one does not release or refresh such a lock taken by a newer one.
- Breaking: `Cache.flushLocks()` on a store of another package without `LockFlushingCacheStore` throws an `UnsupportedError`, as Laravel's `flushLocks` throws; it returned without releasing anything.
