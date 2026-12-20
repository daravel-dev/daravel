### Added

- `dartisan schema:diff` compares the schema the migrations build with a live database. It runs the migrations in an empty scratch database (`--scratch`, or a temporary database on the compared database's server, dropped afterwards; a temporary file for SQLite) and compares the result with the database of `--connection`. For each table and column it lists what one side lacks, and differences in type, nullability, default, generation and auto increment. It exits 0 when the database matches, 1 on a difference and 2 when it could not run, so CI can gate a cutover to a Laravel-built database. `--tables` limits the comparison. The migrations run in an application of their own whose only connection is the scratch database, so a migration that writes through `DB`, pushes a `database` queue job or fires an event whose listener writes, writes there; one that names another connection fails. The temporary database is dropped also when a migration throws and on Ctrl-C or `SIGTERM` (exit 130 or 143). `APP_ENV=production` needs `--force`, and `mcp:serve` does not open it there (#923, #540).
- `ColumnInfo.defaultIsExpression` tells an expression default (`unix_timestamp()`, `CURRENT_TIMESTAMP`, `nextval(...)`) from a literal (`'draft'`, `0`, `NULL`). It reads MySQL's `DEFAULT_GENERATED` mark, and on MariaDB, PostgreSQL and SQLite whether the default is a quoted or literal value. A `mysql` connection to a MariaDB server reads it as MariaDB's. `SchemaGrammar.isLiteralDefault` is the shared test (#923).

- The SQLite connection option `read_only` (`true`) opens the file only to read it: a file that does not exist is an error instead of a new database, the journal mode is left as it is (not switched to WAL), and every write fails (`PRAGMA query_only`). `SqliteDriver(readOnly: true)` does the same. `schema:diff` opens a SQLite database it compares this way (#923).

### Fixed

- `Schema.getTables` on PostgreSQL listed no table whose name starts with `pg` and one more character (`pgpayments`), and on SQLite none starting with `sqlite` and one more character (`sqlitedata`): the `_` of the filter of the system tables was a wildcard. `dropAllTables` (and so `migrate:fresh`) now drops those tables too, and a SQLite table rebuild inside a transaction sees such a table that references it (its `ON DELETE` actions are refused, not run) (#923).
- `Schema.getColumns` on PostgreSQL reports an identity column (`GENERATED ... AS IDENTITY`) as auto-incrementing, as it did a `serial` one (#923).
- On SQLite, `ColumnInfo.defaultIsExpression` is false for a bare word (`DEFAULT draft`, a string to SQLite) and a hexadecimal number (`DEFAULT 0x10`) (#923).

### Upgrade notes

- `SchemaDiff`, `SchemaDiffCommand`, `SchemaDifference`, `SchemaDifferenceKind`, `readSchema`, `diffSchemas`, `sameDatabase` and `temporaryDatabase` are new public names of `package:dartisan_cli/dartisan_cli.dart`. A file that imports one of them and another library with one of those names has to hide one of the two.
- The query of `PostgresSchemaGrammar.compileColumns` also selects `is_identity AS identity`. Code that runs it directly gets that extra key in each row.
- The query of `MySqlSchemaGrammar.compileColumns` also selects `VERSION() AS server`. Code that runs it directly gets that extra key in each row.
