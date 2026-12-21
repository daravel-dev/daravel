### Added

- `DatabaseManager.transactionUsableOn([connection])`: whether the zone's transaction on a connection can still run queries (false outside one, or once a savepoint that could not be rolled back ended it), asked of the transaction itself, without a query that listeners would see (#964).
- `DatabaseManager.holdsTransactionOn([connection])`: whether the zone runs inside a transaction on a connection, also one around a transaction on another connection, which `inTransactionOn` does not see (#964).
- `NonDatabaseQueueDriver`: a marker for a queue driver that keeps its jobs outside the application's databases; `MemoryQueue`, `SyncQueue` and `daravel_redis`'s `RedisQueue` implement it, and Pulse's dashboard keeps its deadline for their sizes inside a transaction (#964).
- `PulseTransactionEndedException` (`daravel_pulse`): what a Pulse dashboard read inside an application transaction throws when its error ended that transaction, with the `connections` and the read's error as `cause` (#964).
- Database exception wrappers can implement `TransactionFailure` to let the transaction retry policy classify their `cause` (#964).

### Changed

- Pulse's dashboard asks whether a read left the application's transaction usable of the transaction itself, not with a `SELECT 1`: a query listener of the application that throws no longer makes a recoverable read error look as if it ended the transaction (#964).
- Pulse's dashboard reads that use no connection with an open transaction of the application (a Redis, memory or sync queue's size, failed jobs kept in memory, a database storage on another connection) keep their five-second deadline inside a transaction, while a queue driver of the application, which may wrap the database queue, is read in a savepoint without it unless it implements `NonDatabaseQueueDriver`; the queue size and failed-job reads now have that deadline outside transactions too (#964).
- `DatabasePulseStorage.store` inside a transaction on another connection that runs inside one on the storage's connection answers `false` instead of waiting for that transaction, for ever on SQLite (#964).

### Fixed

- When a child savepoint cannot roll back, the enclosing transaction or savepoint fails even if its body catches the error. It attempts rollback and runs only its rollback callbacks (#964).
- Pulse resolves the queue driver once per size read. A failed factory leaves that size unknown (#964).
- Pulse checks the manager and connection of each database storage, queue and failed-job provider so reads inside that manager's transaction wait for their savepoint (#964).
- When PostgreSQL refuses a savepoint, Daravel marks the enclosing level unusable and Pulse raises `PulseTransactionEndedException` instead of showing fallback data (#964).
- `DB.transaction(attempts: n)` retries deadlocks and other retryable errors wrapped in `PulseTransactionEndedException` (#964).
- A transaction listener that throws when a transaction committed, even with a deadlock or busy error, no longer runs the body again under `DB.transaction(attempts: n)` or runs its rollback callbacks; the `afterCommit` callbacks still run, and the listener's error reaches the caller (#964).

### Upgrade notes

- `TransactionFailure` is a new public name in `package:daravel/daravel.dart` and `package:daravel/database.dart`. If another import defines that name, hide it on one import.
- `NonDatabaseQueueDriver` is a new public name of `package:daravel/daravel.dart`: a file that imports it and another library with that name has to hide one of the two.
- `PulseTransactionEndedException` is a new public name of `package:daravel_pulse/daravel_pulse.dart`: a file that imports it and another library with that name has to hide one of the two.
