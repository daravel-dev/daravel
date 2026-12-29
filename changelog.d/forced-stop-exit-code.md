### Added

- `SHUTDOWN_REPORT_FORCED=true` ends a server with exit code 13 instead of 0 when its stop cut requests or jobs off because `SHUTDOWN_TIMEOUT` was over (#846), also with several isolates and with `APP_PROCESSES`. Off by default: systemd and scripts take any code but 0 for a failure (`SuccessExitStatus=13` in the unit tells systemd otherwise). A process of `APP_PROCESSES` that a signal ended in the stop, as the system does out of memory, counts too, and so does the crash of one that a swap was replacing. A clean stop, a crash, the memory limit and a second signal keep their codes.

### Fixed

- A process of `APP_PROCESSES` that drains is not ended by a second `SIGTERM`, with its requests in flight. It got two at every stop under systemd, which signals each process of a unit, and the supervisor signals them too; `KillMode=mixed` in the unit avoids the second one. The supervisor still kills a process that takes longer than `SHUTDOWN_TIMEOUT`, and a server without one still ends at the second signal.

### Upgrade notes

- `ServeOptions.reportForcedStop` and `ServeOptions.forcedStopExitCode` are new public names.
