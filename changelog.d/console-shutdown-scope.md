### Added

- `dartisan_cli`: a shutdown scope for console commands. `app.shutdownScope` (a `ShutdownScope`) inside `DaravelCommand.withApp` takes work with `track(future)` and periodic tasks with `periodic(period, task)`. When the command returns, the scope stops, and the application closes its connections (Redis, database, broadcasting) only once that work has ended, within `SHUTDOWN_TIMEOUT` (30s by default). Work still running at that point is abandoned, logged as a warning, and the command returns 1. `withApp(..., trapStopSignals: true)` makes `SIGINT` and `SIGTERM` stop the scope instead of ending the process, as Laravel's `trap()` does: the command sees `stopping` and `stopped`, it and its work get `SHUTDOWN_TIMEOUT` from the signal, a second signal abandons them at once, and an abandoned drain ends the process with exit code 1. The errors of tracked work are logged and swallowed. A command that tracks nothing and does not trap the signals behaves as before. (#860)

### Upgrade notes

- `ShutdownScope` and the `ApplicationShutdownScope` extension (`shutdownScope` on `Application`) are new public names of `package:dartisan_cli/dartisan_cli.dart`. A file that imports another library with one of those names has to hide one of the two.
