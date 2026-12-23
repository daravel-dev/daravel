### Upgrade notes

- Breaking: PostgreSQL: a single `DateTime` bound to a text type (`text`, `varchar`, `char`, `citext`, `?::text`, `? || 'x'`) is `2024-07-01T17:30:00.000Z`, as it is in a list. It was stored with quote characters around it, `'2024-07-01T17:30:00.000Z'`. The date types store what they did, and a date that a model cast writes was never quoted. List the text columns with `SELECT table_schema, table_name, column_name FROM information_schema.columns WHERE udt_name IN ('text', 'varchar', 'bpchar', 'citext') AND table_schema NOT IN ('pg_catalog', 'information_schema')`, and for each one a `DateTime` is written to, take the quotes off with the same script: `where('note', date)` does not find a value that still has them. A date that SQL put into a longer text or into JSON (`jsonb_build_object('at', ?::text)`) has the quotes inside and is not found by the script. A `DateTime` bound as a `tsquery` was read as a quoted word and is refused now: bind the words as text. MySQL, MariaDB and SQLite store `2024-07-01 17:30:00` and are not affected; for the same text on every database, bind `formatDateTime(date)`.

### Fixed

- PostgreSQL: `where` with a `DateTime` on a text column or a JSON path (`data->at`) compares with `2024-07-01T17:30:00.000Z`. It compared with that text in quotes.
