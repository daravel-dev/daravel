### Added

- The migration lock is one per schema on PostgreSQL: applications or tenants that share a database, each with a schema of its own (`DB_SEARCH_PATH`, `DB_SCHEMA`), migrate at the same time, and only those whose `migrations` table is the same one wait for each other (#1043).

### Changed

- `Cache.flexible` asked for a type its store does not give back (`List<Map<String, Object?>>`, what `DB.table(...).get()` returns, on a store that keeps JSON: `redis`, `file`, `database`) logs a warning, once per type and isolate, that says so and what to ask for. It computed on every call without a word; it still does, and such callers do not wait for each other (#1043).
- The background refresh of `Cache.flexible` extends its lock while the callback runs, for up to 15 minutes. One that took longer than 30 seconds was started a second time by a stale hit in another isolate or process (#1043).

### Upgrade notes

- Breaking: `migrate` through a PgBouncer that has a single server connection to give (`default_pool_size=1`) fails within 10 seconds in transaction mode and after `DB_MIGRATION_LOCK_TIMEOUT` in session mode, before it changed anything, with a `MigrationLockException` that says why: the new migration lock keeps one connection, and the migrations need another. Give the pool two for each release or tenant that migrates at the same time, and one for each that waits, migrate past the pooler, or set `DB_MIGRATION_LOCK_TIMEOUT=off`, which migrates without a lock as 1.30 did (#1043).
- Breaking: `migrate` on SQLite needs to write the lock file `<database>-migrate` beside the database. A user that may not (a directory it cannot write to, a lock file left by `root`) gets an error that names the file, before anything ran; let it write there, or set `DB_MIGRATION_LOCK_TIMEOUT=off` (#1043).
- `CacheTypeException` is a new public name of `package:daravel/daravel.dart`: a file that imports it and another library with that name has to hide one of the two. A handler of your own for `CacheRepository.onRefreshError` gets one for a `Cache.flexible` whose stored value is not of the type asked for (#1043).
- Breaking: an application whose `serve()` was refused (a setting, a taken port) has been released, and calling `serve()` on it again throws a `StateError` that names the first failure (the same error again when the boot failed), where 1.30 tried again: build another application for each try (#995).
