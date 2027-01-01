### Fixed

- Unique jobs: a cache store may keep its locks in another store than its values (`lockStore` of `CacheManager.extend`). When that is the database, a lock whose transaction rolled back before its job was pushed is taken again now; it was left out, so a second job of the id could be queued. And when only the values are in the database, such a rollback no longer drops the job, whose lock it did not touch.
