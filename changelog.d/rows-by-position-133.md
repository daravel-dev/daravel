### Added

- `package:daravel/database_driver.dart`, for packages that bring their own database driver: `ColumnSelect`, with which a driver gives the models of a query their rows as lists of values under one table of column names (`ColumnRows`, `ColumnTable`), instead of a map for each row. The drivers of MySQL, MariaDB, PostgreSQL and SQLite do. A driver without it works as before. These classes may change in a minor release.
