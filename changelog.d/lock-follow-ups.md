### Added

- The migration lock is one per schema on PostgreSQL: applications or tenants that share a database, each with a schema of its own (`DB_SEARCH_PATH`, `DB_SCHEMA`), migrate at the same time, and only those whose `migrations` table is the same one wait for each other (#1043).
