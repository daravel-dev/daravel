### Fixed

- Unique jobs with a cache store that keeps its locks in another store than its values (`lockStore` of `CacheManager.extend`): when only the locks are in the database, a lock whose transaction rolled back before its job was pushed is taken again; it was left out, and a second job of the id could be queued. When only the values are there, such a rollback no longer drops the job.
- Unique jobs: when several dispatches of one id failed at once, and the lock store with them, the process remembered the lock of one of them only. If the store had that of another, the next dispatches of the id in this process were skipped though no job was queued, at worst until `uniqueFor` ended. Each of these locks is given back before the next dispatch now.
