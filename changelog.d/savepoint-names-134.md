### Fixed

- MySQL and MariaDB: a `RELEASE SAVEPOINT` in SQL of the application that names the savepoint of a nested `DB.transaction` (`daravel_sp_2` and so on) is answered by the server. After a `CREATE` or another statement that commits, it was not sent, and told as done.

### Added

- `SavepointExecutor` in `package:daravel/database_driver.dart`, for a database driver of a package: `DB.transaction` sets, releases and goes back to its savepoints through it, so that the driver does not have to tell them by their text from those of the application.

### Upgrade notes

- New public name in `package:daravel/database_driver.dart`: `SavepointExecutor`. An application with a class of that name that imports the library hides it there: `hide SavepointExecutor`.
