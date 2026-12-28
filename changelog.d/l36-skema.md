### Added

- `useCurrentOnUpdate()` on a column of a migration, as Laravel's: on MySQL and MariaDB the server sets a `timestamp` or `dateTime` column to the current time at each update of its row (`ON UPDATE CURRENT_TIMESTAMP`, with the column's precision), with a default or without one. PostgreSQL and SQLite ignore it, as in Laravel. A `change()` drops it unless it is named again. `dartisan schema:diff` finds no difference between such a column of Laravel's and ours (#967).

### Upgrade notes

- New public names in `package:daravel/daravel.dart`, both of `ColumnDefinition`: `useCurrentOnUpdate` and `usesCurrentOnUpdate`. A migration that wrote `defaultRaw('CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP')` goes on working; name one of the two, not both.
