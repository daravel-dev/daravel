### Fixed

- `daravel_horizon`: the process of `dartisan horizon` ends once Horizon has stopped. It printed `Horizon stopped.` and stayed, on `SIGTERM`, `SIGINT` and `horizon:terminate` alike, because the command left open the port its workers reach the coordinator through: a process manager then waited out its own stop timeout before killing it, and the exit code 75 that asks for a restart after a kill on SQLite was never delivered.
- `daravel_horizon`: `horizon:terminate --wait` ends for the supervisor embedded in a server (`serve --embed-worker=horizon`). The status written at the stop still listed the workers and was not written again, so the command waited its full ten minutes for workers that were gone; the master now writes the status once more when every worker has exited.
