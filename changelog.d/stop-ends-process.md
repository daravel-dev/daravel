### Changed

- A server that `SIGTERM` or `SIGINT` stopped, or that stopped itself at `SERVER_MEMORY_RESTART_PERCENT`, ends its process. Something the application left behind, such as a timer or a `withShutdown` hook that never returns, kept it running before, with the port closed. Once the requests have ended, the release of the application has `SHUTDOWN_TIMEOUT` and two seconds; then the process ends, with the exit code it would have had, and an error in the log says what was still running.

### Upgrade notes

- Breaking: after a signal, code that `main` runs after `Application.serveWith`, `withShutdown` hooks and the `shutdown` of providers together have `SHUTDOWN_TIMEOUT` and two seconds (32 by default) from the last request on. Raise `SHUTDOWN_TIMEOUT` when yours need longer. The workers of a server with several HTTP isolates had such a limit already.
