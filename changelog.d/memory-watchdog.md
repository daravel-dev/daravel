### Added

- A server that nears the memory limit of its container (cgroup v1 and v2) logs one warning at 80% of it, where it went on without a word until the kernel killed it with every request in flight. `SERVER_MEMORY_WARN_PERCENT` moves the threshold, `0` turns it off. The page cache is not counted, and the warning needs five readings in a row, five seconds apart, with a garbage collection asked for in between. See [Operations](docs/guide/operations.md#near-the-memory-limit).
- `SERVER_MEMORY_RESTART_PERCENT` (off by default) makes the server drain as on `SIGTERM` at that part of the limit and exit with code 12, for its process manager to start it again; with `APP_PROCESSES` the process that holds the most memory is replaced instead, one at a time, while the others serve. `SERVER_MEMORY_FAIL_READINESS=true` makes `/up/ready` fail from the warning on, for several instances behind a load balancer.

### Upgrade notes

- `package:daravel/daravel.dart` and `http.dart` export a new name, `MemoryThresholds` (`ServeOptions.memory`): a class of yours with that name takes precedence over it, but two libraries that both export one now conflict.
- `Application.serveWith` and `Supervisor.exitCode` can also be 12, only with `SERVER_MEMORY_RESTART_PERCENT` set.
