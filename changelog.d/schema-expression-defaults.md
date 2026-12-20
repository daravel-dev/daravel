### Added

- `defaultRaw` takes an expression per database: `defaultRaw('unix_timestamp()', sqlite: "CAST(strftime('%s', 'now') AS INTEGER)", postgres: 'extract(epoch from now())::integer')`. `sqlite:`, `postgres:`, `mysql:` (MySQL, and MariaDB unless `mariadb:` is given) and `mariadb:` replace the first argument on theirs, so a migration can reproduce an expression default of a Laravel-owned table and still build the SQLite test database (#540). `ColumnDefinition.rawDefaultFor(dialect)` reads the default for one database, `SchemaGrammar.defaultExpression` writes it as that database takes it, and `SchemaGrammar.needsDefaultParentheses` tells whether it needs parentheses.

### Fixed

- On SQLite and MySQL, an expression given to `defaultRaw` is put in parentheses when it needs them, as both require for an expression default (MySQL from 8.0.13): `DEFAULT unix_timestamp()` was a syntax error there, and is now `DEFAULT (unix_timestamp())`. A literal, a bare word such as `CURRENT_TIMESTAMP`, an expression already in parentheses and, on MySQL, the current time with a precision or `ON UPDATE` are written as before, as is every expression on PostgreSQL and MariaDB (#540).
- A SQLite table rebuilt for a change (`change()`, a new unique column or foreign key) failed to create when one of its columns had an expression default: `PRAGMA table_info` reports the default without its parentheses, and the rebuilt `CREATE TABLE` wrote it so. It is written in parentheses again (#540).
