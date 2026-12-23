### Added

- `WorkerRestartOutcome.killed` tells whether a rolling restart (`Supervisor.rollingRestart`) had to kill the worker because its drain timed out, which cuts off the requests it was still answering. `RollingRestart.summary` and the log count them: `restarted 4 (1 killed)`, where they said `restarted 4`.

### Fixed

- On Windows a server with several isolates answers its new connections without a wait again after a worker isolate crashed, or was killed because it was blocked or not ready in time. `dart:io` there went on handing connections to the ended isolate, although the worker had been replaced, and such a connection waited until the next one came: a short delay under steady traffic, a timeout at the client when there was little. The supervisor now collects the garbage of the process when a worker ends that way, which releases its listener, and logs a warning with the time it took. When the garbage cannot be collected, an error in the log says so. Linux and macOS are not affected, and nothing is collected there.
