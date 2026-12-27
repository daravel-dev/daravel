### Upgrade notes

- Rate limits counted in the `file` cache store (`CACHE_LIMITER=file`) are kept under another key: windows open at the upgrade start over once, and during a deployment that runs old and new processes beside each other each counts for itself.
- `FileStore` has the new methods `hitWindow` and `currentWindow`, as a `WindowCounterStore`.

### Fixed

- The `file` cache store counts a rate limit in one entry, the hits and the end of the window together, in one write. Before, a process killed while its window ended could leave a count without an end, which refused that key for good.
