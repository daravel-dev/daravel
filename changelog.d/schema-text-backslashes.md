### Fixed

- A text with a backslash keeps it in a migration on MySQL and MariaDB, given to `defaultTo()` or as a value of `enumeration()`: `defaultTo(r'App\Models\User')` made the default `AppModelsUser`, and a text that ended with a backslash was a syntax error. A `comment()` kept it already. PostgreSQL gets such a text as `E'...'`, which a server with `standard_conforming_strings` off reads the same.

### Upgrade notes

- Breaking: a migration that doubled the backslashes of a default or of an enumeration value for MySQL itself writes two when it runs again, for a new database: write them once. So does one on a connection whose `modes` has `NO_BACKSLASH_ESCAPES`: give its default with `defaultRaw()`. Tables that exist keep the default they got; `t.string('type').defaultTo(r'App\Models\User').change()` mends one without its backslashes.
