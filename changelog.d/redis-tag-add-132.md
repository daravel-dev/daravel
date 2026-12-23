### Fixed

- `Cache.tags([...]).add(key, value)` without a `ttl` on Redis puts the key on the lists of its tags, so `flush()` deletes it; until now it stayed for good. An `add` that finds the key there no longer changes when `dartisan cache:prune-stale-tags` takes it off the lists: with a shorter `ttl` than the key's own, a later `flush()` missed it.
