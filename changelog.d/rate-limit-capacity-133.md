### Changed

- Rate limits counted by the server itself: when more than 100,000 keys have an open window, the counts with the fewest hits go first (1 hit, then 2 to 3, 4 to 7 and so on), and of equal ones the least recently used. The server logs a warning the first time that an open window is dropped.
- `MemoryRateLimitStore` removes keys once it holds a sixteenth more than `maxKeys`, all at once, so `size` can be that much above `maxKeys`.
- New public names: `MemoryRateLimitStore(onLiveEviction:)`, `MemoryRateLimitStore.defaultMaxKeys`.
