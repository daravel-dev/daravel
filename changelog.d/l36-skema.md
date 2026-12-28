### Added

- `useCurrentOnUpdate()` on a column of a migration, as Laravel's: on MySQL and MariaDB the server sets a `timestamp` or `dateTime` column to the current time when an update changes its row (`ON UPDATE CURRENT_TIMESTAMP`, with the column's precision), with a default or without one. PostgreSQL and SQLite ignore it, as in Laravel. A `change()` drops it unless it is named again. `dartisan schema:diff` finds no difference between such a column of Laravel's and ours (#967).
- `charset()` and `collation()` on a column of a migration and on its table, as Laravel's: `table.string('code').charset('latin1').collation('latin1_bin')`, and `table.charset('latin1')` in `Schema.create`. MySQL and MariaDB take all of them, PostgreSQL and SQLite the collation of a column only and ignore the rest, as in Laravel. A name with anything but the letters of such names is an `ArgumentError`. `dartisan schema:diff` does not compare character sets and collations (#967).

### Upgrade notes

- New public names in `package:daravel/daravel.dart`: `useCurrentOnUpdate`, `usesCurrentOnUpdate`, `charset`, `charsetName`, `collation` and `collationName` of `ColumnDefinition`; `charset`, `charsetName`, `collation` and `collationName` of `Blueprint`; `collateClause` and `tableOptions` of `SchemaGrammar`. A migration that wrote `defaultRaw('CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP')` goes on working; name one of the two, not both.
