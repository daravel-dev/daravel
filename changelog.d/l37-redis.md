### Upgrade notes

- `daravel_redis`: boot warns when `CACHE_STORE=redis` and `QUEUE_CONNECTION=redis` share a database (`REDIS_CACHE_DB` equal to `REDIS_DB`, or a cluster) and the names of the queue's keys begin with `CACHE_PREFIX` (an empty one, or `daravel`): `cache:clear` deletes the queued jobs there. Set another `CACHE_PREFIX` or database.

### Fixed

- `daravel_redis`: with `COMPAT_LARAVEL_VERSION=10` or lower, `cache:clear` deleted every key that begins with `CACHE_PREFIX`, without the `:` that the cache's keys have behind it: with the prefix `dar` the queue (`daravel:queue:…`) in the same database as well.
