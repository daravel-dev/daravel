### Changed

- `daravel` and `daravel_scout` now require `postgres: ^3.8.0` (was `^3.7.2`, which a new application already resolved to 3.8.0).

### Upgrade notes

- Breaking: PostgreSQL: with `package:postgres` 3.8.0 some raw values change. A `numeric` between -1 and 0 reads as `-0.50`, not `-.50`; `numeric[]` reads as a list of decimal strings, and `oid` and `regclass` as an `int`, where all three were `UndecodedBytes`. Code that decoded those bytes itself, or compared the text `-.50`, needs a change; `Cast.decimal` and `Cast.decimalString` give what they gave.

### Fixed

- PostgreSQL: a `DB.unprepared` script in which two statements return rows no longer fails with `Bad state: Future already completed` after the server has run it, and a `NaN` or an infinity in a `List<double>` is stored.
