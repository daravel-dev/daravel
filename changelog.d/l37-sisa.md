### Added

- With `APP_DEBUG=true` the error page has a solution for an `APP_KEY` that is missing (`dartisan key:generate`) or cannot be used (where to look), and the terminal prints, above the stack trace of an exception that a request left unhandled, the first frame of the application with its line of source and the command of a built-in solution (`run: dartisan migrate`). The JSON body, the `json` channel and the log files are as they were (#441).

### Changed

- The boot names the command for an `APP_KEY` that cannot be used: `dartisan key:generate --force`, since `key:generate` alone keeps the key that is there.

### Fixed

- `daravel_pulse`: a dashboard read of a storage, queue or failed-job wrapper of the application is a savepoint in the open transactions of every `DatabaseManager`, also of one that only the wrapper knows (`db.forConnection(…)`), where it saw those of the container's manager only: a failed read left its writes in such a transaction, and one that ended it (a MySQL deadlock) was answered as a failure of the dashboard alone, so the callbacks of `afterCommit` ran (#990).
