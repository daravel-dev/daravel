### Fixed

- A Redis connection asked for while `RedisManager.close()` closes the others stays with the manager, and the next `close()` or the shutdown closes it. One asked for while the shutdown itself closes them stays open, as one asked for after the shutdown does. `close()` failed with a `ConcurrentModificationError` and left connections open, or forgot the new one.
