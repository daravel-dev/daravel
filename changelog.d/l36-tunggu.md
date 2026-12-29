### Added

- `ShutdownScope.cancellation`: a `CancellationToken` that is cancelled when a command's stop abandons the work it tracked, at `SHUTDOWN_TIMEOUT` or by a second stop signal. Work started with `app.shutdownScope.cancellation.run(...)` ends by itself then, its transaction rolled back, instead of going on while the application closes (issue #157).

### Changed

- PostgreSQL (both clients) and MySQL/MariaDB: work that is cancelled while it waits for a connection of the pool (a request past its timeout with `HTTP_CANCEL_ON_TIMEOUT=enforce`, a job past its own, any `CancellationToken`) leaves the queue at once with its `OperationCancelledException`. It used to stand there until its turn, take the connection and give it back unused. A connection that was being opened for it goes to the next one that waits, or into the pool (issue #157).

### Upgrade notes

- `ShutdownScope` has a new public member, `cancellation`. Nothing runs with it unless a command says so.
