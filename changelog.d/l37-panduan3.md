### Fixed

- `dartisan client:flutter --state=…`: the providers, cubits and blocs left out each `map` field that a route declares, so they did not compile when it is required and could not send it when it is not. Only the untyped `body` and `query` are left out now.
- `daravel_log_viewer`: the Delete button was refused with a 419 in an application with sessions, as it did not send the CSRF token.
- `daravel_log_viewer`: `DELETE /log-viewer/api/files` without a `file` deleted the newest log file. It is a 404 now.
