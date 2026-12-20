### Added

- `DatabaseManager.transactionUsableOn([connection])`: whether the zone's transaction on a connection can still run queries (false outside one, or once a savepoint that could not be rolled back ended it), asked of the transaction itself, without a query that listeners would see (#964).
- `DatabaseManager.holdsTransactionOn([connection])`: whether the zone runs inside a transaction on a connection, also one around a transaction on another connection, which `inTransactionOn` does not see (#964).
- `PulseTransactionEndedException` (`daravel_pulse`): what a Pulse dashboard read inside an application transaction throws when its error ended that transaction, with the `connections` and the read's error as `cause` (#964).

### Changed

- Pulse's dashboard asks whether a read left the application's transaction usable of the transaction itself, not with a `SELECT 1`: a query listener of the application that throws no longer makes a recoverable read error look as if it ended the transaction (#964).
- Pulse's dashboard reads that use no connection with an open transaction of the application (a Redis queue's size, failed jobs kept outside the database, a database storage on another connection) keep their five-second deadline inside a transaction; the queue size and failed-job reads now have that deadline outside transactions too (#964).
- `DatabasePulseStorage.store` inside a transaction on another connection that runs inside one on the storage's connection answers `false` instead of waiting for that transaction, for ever on SQLite (#964).

### Upgrade notes

- `PulseTransactionEndedException` is a new public name of `package:daravel_pulse/daravel_pulse.dart`: a file that imports it and another library with that name has to hide one of the two.
