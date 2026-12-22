### Changed

- The unique, `WithoutOverlapping` and debounce locks of queued jobs are taken under Laravel's key names only. Since 1.28.0 each was taken and written a second time under the name Daravel used before (`unique:<jobName>:<id>`, `overlap:[<jobName>:]<key>`, `debounced_job:<jobName>:<id>`), so a unique job now costs one lock at dispatch and one release, where it cost two of each (#842).

### Upgrade notes

- Breaking: a rolling deploy from 1.27 or earlier straight to 1.31 no longer excludes jobs across the two versions: an old and a new instance can both queue the same unique job, run the same `WithoutOverlapping` key at once, or both run a debounced job. Deploy a release from 1.28 to 1.30 first, or stop the old workers and dispatchers and drain the queue before the deploy (#842).
- During a rolling deploy from 1.28, 1.29 or 1.30, a unique job that an old instance dispatched and a 1.31 worker finished leaves its second key behind, for its `uniqueFor` and at most one hour: until then the old instances still skip a dispatch of that id, and those of 1.31 accept it. Dispatch again what must not be missed, or keep the deploy short. The same holds after a rollback from 1.31 (#842).
- Breaking: `QueueLockKeys.legacyKeys`, `legacyWindow`, `legacyTtl`, `legacyUnique`, `legacyOverlap`, `legacyDebounce` and `uniqueKeysOf`, and `JobProcessor.legacyDebounceKey`, are removed. Code that releases the unique lock of a queued job releases the `uniqueKey` of its payload; `QueueLockKeys.unique`, `overlap` and `debounce` build the names (#842).
