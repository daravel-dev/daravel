### Fixed

- `Cache.tags([...]).add(key, value)` without a `ttl` on Redis puts the key on the lists of its tags, so `flush()` deletes it; until now it stayed for good. An `add` with a `ttl` no longer changes when `dartisan cache:prune-stale-tags` takes a key off the lists that is there already, or that a `forever` or a `put` with a longer `ttl` writes at the same moment: a later `flush()` could miss it. An `add` with a `ttl` of a key that was kept for ever and then forgotten stays on the list of its tag past that `ttl`, until the next `flush()`.
