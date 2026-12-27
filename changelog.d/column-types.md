### Added

- `float()` of a migration takes a `precision`, 53 bits unless told otherwise, as in Laravel: `table.float('ratio', precision: 24)` makes a single-precision column on PostgreSQL, MySQL and MariaDB.

### Changed

- `float()` makes a double precision column on PostgreSQL, MySQL and MariaDB, as Laravel's does. It made a single precision one, which keeps about seven digits: `123456789.125` came back from MySQL as `123457000.0`.
- `uuid()`, `foreignUuid()` and `uuidMorphs()` make a `UUID` column on MariaDB from 10.7 with the `mariadb` driver, as in Laravel, where they made `CHAR(36)`. With the `mysql` driver it stays `CHAR(36)`, on a MariaDB server too.

### Upgrade notes

- Breaking: with the `mariadb` driver on MariaDB 10.7 or newer, a new migration whose `foreignUuid()` refers to a `CHAR(36)` id made before fails, since MariaDB ties columns of one type only: write `table.char('user_id', length: 36)` and `table.foreign(['user_id']).references('id').on('users')` for it. Where the old migrations run again, for a test database or a new installation, all of them make `UUID`; such a column refuses a text that is no UUID and gives one in capitals back in small letters.
- The types of a migration change for tables made from now on only. `dartisan schema:diff` reports the difference of a table made before (`float` and `double`, `char(36)` and `uuid`): change its columns in a new migration, `table.float('ratio').change()`, or write the old migration as the table is, `table.float('ratio', precision: 24)`, `table.char('id', length: 36)`.

### Fixed

- `date('day').useCurrent()` works on MySQL, which refused its default (`Invalid default value for 'day'`), and gives the day on SQLite, which stored a date with a time in the column.
