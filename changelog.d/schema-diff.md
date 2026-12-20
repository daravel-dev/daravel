### Added

- `dartisan schema:diff` compares the schema the migrations build with a live database. It runs the migrations in an empty scratch database (`--scratch`, or a temporary database on the compared database's server, dropped afterwards; a temporary file for SQLite) and compares the result with the database of `--connection`. For each table and column it lists what one side lacks, and differences in type, nullability, default, generation and auto increment. It exits 1 on a difference and 0 when the database matches, so CI can gate a cutover to a Laravel-built database. `--tables` limits the comparison. A migration that writes through `DB` writes into the scratch database. With `APP_ENV=production`, `mcp:serve` does not open it (#923, #540).
- `ColumnInfo.defaultIsExpression` tells an expression default (`unix_timestamp()`, `CURRENT_TIMESTAMP`, `nextval(...)`) from a literal (`'draft'`, `0`, `NULL`). It reads MySQL's `DEFAULT_GENERATED` mark, and on MariaDB, PostgreSQL and SQLite whether the default is a quoted or literal value. A `mysql` connection to a MariaDB server reads it as MariaDB's. `SchemaGrammar.isLiteralDefault` is the shared test (#923).

### Upgrade notes

- `SchemaDiff`, `SchemaDiffCommand`, `SchemaDifference`, `SchemaDifferenceKind`, `readSchema`, `diffSchemas` and `temporaryDatabase` are new public names of `package:dartisan_cli/dartisan_cli.dart`. A file that imports one of them and another library with one of those names has to hide one of the two.
- The query of `MySqlSchemaGrammar.compileColumns` also selects `VERSION() AS server`. Code that runs it directly gets that extra key in each row.
