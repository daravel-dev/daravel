### Added

- `ColumnInfo.onUpdate`, of `Schema.getColumns`: `CURRENT_TIMESTAMP`, or with a precision `CURRENT_TIMESTAMP(6)`, for a column of MySQL or MariaDB that the server sets when an update changes its row (Laravel's `useCurrentOnUpdate()`), in the same spelling for both (#967).

### Upgrade notes

- `dartisan schema:diff` can report a difference, and exit 1, where it found none: `on update`, for a column of MySQL or MariaDB that has `ON UPDATE CURRENT_TIMESTAMP` in only one of the two databases, or with another precision. Where Laravel made the column with `useCurrentOnUpdate()`, name it so in the migration too (`table.timestamp('seen_at').useCurrent().useCurrentOnUpdate()`); without that, a database that Daravel builds keeps the old time at an update.
- Breaking: `SchemaDifferenceKind` of `dartisan_cli` has a new value, `onUpdate`. A `switch` over that enum without a default does not compile until it has a case for it.

### Fixed

- MySQL and MariaDB, with shared reads (`DB_MYSQL_SHARED_READS`): a read that has to run once more, as another in its batch was stopped, waits behind the reads in front of it on that connection no longer than its own request or job may take. It looked only at `DB_QUERY_TIMEOUT` there, and heard that its time was up when the read in front of it had ended. When that connection breaks meanwhile, the read waits for another one of the pool as any query does.
- SQLite: `Schema.getColumns` says that a primary key has `autoIncrement` only when `AUTOINCREMENT` stands in the `CREATE TABLE` as a keyword. A default, a `CHECK`, a comment or the name of another column with that word in it made an ordinary key look like one, to `dartisan schema:diff` too (#967).
- `dartisan schema:diff` sees `ON UPDATE CURRENT_TIMESTAMP` on MySQL and MariaDB. A column that Laravel made with `useCurrentOnUpdate()` and one without it were the same to it (#967).
