### Fixed

- Activity log: `useAttributeRawValues` logs a JSON column as its text on PostgreSQL too, as Spatie does and as it was on SQLite, MySQL and MariaDB. It was logged as an object or a list there.

### Upgrade notes

- Breaking: on PostgreSQL, a JSON column named in `useAttributeRawValues` is now logged as text (`"meta": "{\"floor\":2}"`), no longer as an object or a list. Activities already logged keep theirs: code that reads both decodes the value when it is a string.
