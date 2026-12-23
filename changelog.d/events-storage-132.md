### Fixed

- `EventDispatcher.dispatch`: a listener registered or removed while the job of a queued listener is pushed no longer ends the dispatch with a `ConcurrentModificationError`.
- `ReadThroughDisk.deleteDirectory` answers `true` for a directory that was on the fallback disk only.
