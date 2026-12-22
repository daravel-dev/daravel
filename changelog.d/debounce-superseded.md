### Changed

- The cache entries of a debounced job (two or three small ones for each id) stay for an hour, or ten times `debounceFor` when that is longer, after its last dispatch fell due. They were removed when the job had run. With `QUEUE_UNIQUE_LOCK_STORE` on the `memory` or `process` store they count towards `CACHE_MAX_ENTRIES` or `CACHE_PROCESS_MAX_ENTRIES`.

### Fixed

- A debounced job that a newer dispatch replaced no longer runs after the newest one. In 1.30 and earlier it did in two cases, and only when more than five minutes (or ten times `debounceFor`, when that is longer) had passed since the newest dispatch: the replaced one had a longer delay of its own, or it was waiting for another try. The cache store now remembers the newest dispatch until an hour (or ten times `debounceFor`) after the last older one falls due. During a deploy a job that 1.30 dispatched with such a delay, or put back for another try, can still run after a newer one.
