### Fixed

- `Cache.tags([...]).add(key, value, ttl: ...)` on Redis, at the same moment as a `forever` or a `put` with a longer `ttl` of that key, no longer lists the key for the shorter time. After `dartisan cache:prune-stale-tags` a `flush()` could miss the value, one kept for ever included. An `add` with a `ttl` of a key that was kept for ever and then forgotten stays on the list of its tag past that `ttl`: `cache:prune-stale-tags` leaves it there, and the next `flush()` takes it off.
