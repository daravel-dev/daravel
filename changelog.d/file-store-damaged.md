### Added

- `DamagedCacheEntryException`: `getStrict` and `manyStrict` of the `file` store throw it for an entry whose file is empty, cut off or not one of the store, as a power failure can leave it. It names the file, not the key. `get` and `many` still take such an entry for a miss, and `remember` computes and stores it again.
- `FileStore.putDurably`: a `put` that waits until the entry is on the disk. The JWT denylist writes a revocation this way since 1.30.0; other writes stay as fast as they were.

### Changed

- `add` of the `file` store answers `false` for a damaged entry, since the key was there, until the file is older than the `ttl` it is given (without one, until a `put` or `forget`); before, it stored the value as if the key had never been seen. A counter still starts over, and a rate limit goes on counting.
- `Cache.forget` of the `file` store removes whatever is in the entry's place, a directory or a broken link too, and a `put` replaces a directory. `cache:prune-expired` also deletes a cut entry whose file still tells that it has expired.
- Maintenance mode kept in a `file` cache store (`APP_MAINTENANCE_DRIVER=cache`) stays on when its entry is damaged, without the options of `dartisan down`, until `dartisan up`.

### Upgrade notes

- With `CACHE_STORE=file`, sessions in the cache (`SESSION_DRIVER=cache`), of MCP and of Teobiefy whose entry is damaged count as ended.
- New public names: `DamagedCacheEntryException`, `FileStore.putDurably`.

### Fixed

- A strict read of the `file` cache store took a damaged entry for one that is not there; it is an error now.
