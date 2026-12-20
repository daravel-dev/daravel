### Fixed

- A worker isolate of the server (`APP_ISOLATES` above 1) that the supervisor kills or that crashes no longer leaves its PostgreSQL, MySQL or MariaDB sessions open until the process exits, with their transactions and row locks. Killing an isolate does not close its sockets, so a request killed inside a transaction kept its rows locked, and every later write to them waited. The supervisor kills a worker that is not ready within the ready timeout, or whose drain in a rolling restart or at the stop runs past `SHUTDOWN_TIMEOUT`. Each worker now reports its sessions about once a second, and the supervisor ends those of a worker it kills or that crashes (`pg_terminate_backend`, `KILL CONNECTION`) from a connection of the main isolate. A connection opened less than a report before the kill is not known, and a SQLite file's lock is released only by a restart of the process: the supervisor logs a warning naming the connection of a killed worker's open SQLite file. `DB_IDLE_TRANSACTION_TIMEOUT` remains the safety net.

### Added

- `DatabaseManager.terminateSession(connection, id)` ends a server session (from `openSessions()` of another manager) from this manager's connection of that name. `Supervisor` takes `terminateSession` to end the sessions of the workers it kills, and logs a warning without it; `serveWith` passes one. `Supervisor.sessionReportInterval` is how often a worker reports, and `WorkerSessions` is the report. `DatabaseManager.openSqliteFiles()` lists the open connections on a SQLite file.
- `DatabaseManager.openSessions()` also lists a connection that `closeAll` is still closing, or left behind because its close timed out, while its sessions are open.

### Upgrade notes

- To end a killed worker's sessions, the main isolate of a server with several HTTP isolates opens a connection of its own to that database, which counts toward the server's connection limit until the server stops.
- `WorkerSessions` is a new public name of `package:daravel/daravel.dart`: a file that imports it and another library with that name has to hide one of the two.
