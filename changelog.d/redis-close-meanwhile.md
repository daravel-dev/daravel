### Fixed

- A Redis connection asked for while `RedisManager.close()` closes the others stays with the manager, and the next `close()` or the shutdown closes it. `close()` failed with a `ConcurrentModificationError` and left connections open, or forgot the new one.
