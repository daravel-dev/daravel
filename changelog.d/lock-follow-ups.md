### Added

- The migration lock is one per schema on PostgreSQL: applications or tenants that share a database, each with a schema of its own (`DB_SEARCH_PATH`, `DB_SCHEMA`), migrate at the same time, and only those whose `migrations` table is the same one wait for each other (#1043).

### Upgrade notes

- Breaking: `migrate` through a PgBouncer in transaction mode that has a single server connection to give (`default_pool_size=1`) fails within 10 seconds, before it changed anything, with a `MigrationLockException` that says why: the new migration lock keeps one connection, and the migrations need another. Give the pool two (three when two releases may migrate at once), migrate past the pooler, or set `DB_MIGRATION_LOCK_TIMEOUT=off`, which migrates without a lock as 1.30 did (#1043).
- Breaking: `migrate` on SQLite needs to write the lock file `<database>-migrate` beside the database. A user that may not (a directory it cannot write to, a lock file left by `root`) gets an error that names the file, before anything ran; let it write there, or set `DB_MIGRATION_LOCK_TIMEOUT=off` (#1043).
