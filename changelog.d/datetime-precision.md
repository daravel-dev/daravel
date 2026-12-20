### Added

- `precision:` on `Blueprint.dateTime`, `timestamp`, `time` and `timestamps`, and a second positional `precision` on `softDeletes` (`softDeletes('deleted_at', 3)`), as Laravel's: `TIMESTAMP(p) WITHOUT TIME ZONE` and `TIME(p) WITHOUT TIME ZONE` on PostgreSQL, `DATETIME(p)`, `TIMESTAMP(p)` and `TIME(p)` on MySQL and MariaDB with `CURRENT_TIMESTAMP(p)` for `useCurrent()`, ignored on SQLite. The default stays 0, `null` leaves the database's own default, and a precision outside 0 to 6 is an `ArgumentError` (#839).
- `ModelDefinition(dateFormat:)`, Laravel's `$dateFormat`: a PHP `date()` format such as `'Y-m-d H:i:s.v'` that the model writes its `Cast.dateTime`, `Cast.dateTimeFormat` and `Cast.dateTimeIn` attributes and the timestamps of saving, `touch`, `increment`, a query's `update` and soft deletes in. Without it the model writes `Y-m-d H:i:s` as before (#839).
- `dartisan model:sync` warns about a `datetime(p)` or `timestamp(p)` column with a fraction of a second when the model's `dateFormat` writes none, and names the format to give it (#839).

### Changed

- `Schema.getColumns` on PostgreSQL reports a time or timestamp column's `type` with its precision, as Laravel's `format_type`: `timestamp(0) without time zone` where it was `timestamp without time zone`. `dartisan db:table` shows it, and `model:sync` types such columns as before (#839).

### Upgrade notes

- Breaking: on PostgreSQL, code that compares `ColumnInfo.type` of a time or timestamp column with `timestamp without time zone` (or `time without time zone`, `... with time zone`) now gets the type with its precision, `timestamp(0) without time zone` for a column Daravel made; compare the start of the type, or strip the `(p)`.
