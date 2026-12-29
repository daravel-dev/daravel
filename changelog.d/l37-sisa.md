### Added

- With `APP_DEBUG=true` the error page has a solution for an `APP_KEY` that is missing (`dartisan key:generate`) or cannot be used (where to look), and the terminal prints, above the stack trace of an exception that a request left unhandled, the first frame of the application with its line of source and the command of a built-in solution (`run: dartisan migrate`). The JSON body, the `json` channel and the log files are as they were (#441).

### Changed

- The boot names the command for an `APP_KEY` that cannot be used: `dartisan key:generate --force`, since `key:generate` alone keeps the key that is there.

### Upgrade notes

- `EmbeddedWorkers` has a new named argument, `terminateSession`. `Application.serveWith` gives it one, so a server with one HTTP isolate and embedded workers now ends sessions too: set `DB_TERMINATE_ORPHANED_SESSIONS=false` behind ProxySQL, MaxScale or PgBouncer in transaction or statement mode, as with several isolates.

### Fixed

- The debug error page takes the frames of an application whose package name begins with `daravel` (`daravel_shop`) for the application's, and those of `dartisan_cli` for the framework's.
- An embedded worker (queue, scheduler, `withEmbeddedWorker`) that is killed at the stop, that crashes, or that ends without having closed its connections no longer leaves its database sessions open, with their transactions and locks, for as long as the process lives: the server ends them, as those of an HTTP worker (#207). That covers the connections of the application's own `DatabaseManager`, not those of another one that the worker makes. A SQLite file left open is named in a warning.
- `daravel_pulse`: a dashboard read of a storage, queue or failed-job wrapper of the application is a savepoint in the open transactions of every `DatabaseManager`, also of one that only the wrapper knows (`db.forConnection(…)`), where it saw those of the container's manager only: a failed read left its writes in such a transaction, and one that ended it (a MySQL deadlock) was answered as a failure of the dashboard alone, so the callbacks of `afterCommit` ran (#990). Such a read has no deadline of five seconds any more, as inside a transaction of the container's manager.
