### Added

- `dartisan db:restore --if-replica-exists` ends with exit code 0 when nothing was replicated yet, as Litestream's option of that name does, so that `db:restore --disk=s3 --if-missing --if-replica-exists` is a start command for the first deploy too. Without it an empty replica stays an error.

### Fixed

- `dartisan client:flutter --state=…`: the providers, cubits and blocs left out each `map` field that a route declares, so they did not compile when it is required and could not send it when it is not. Only the untyped `body` and `query` are left out now.
- `daravel_log_viewer`: the Delete button was refused with a 419 in an application with sessions, as it did not send the CSRF token.
- `daravel_log_viewer`: `DELETE /log-viewer/api/files` without a `file` deleted the newest log file. It is a 404 now.
- `dartisan db:restore` makes the folder of the database when a new disk does not have it yet, where it ended with a `PathNotFoundException`.
