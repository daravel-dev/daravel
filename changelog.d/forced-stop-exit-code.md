### Added

- `SHUTDOWN_REPORT_FORCED=true` ends a server with exit code 13 instead of 0 when its stop cut requests or jobs off because `SHUTDOWN_TIMEOUT` was over (#846), also with several isolates and with `APP_PROCESSES`. Off by default: systemd and scripts take any code but 0 for a failure (`SuccessExitStatus=13` in the unit tells systemd otherwise). A clean stop, a crash, the memory limit and a second signal keep their codes.

### Upgrade notes

- `ServeOptions.reportForcedStop` and `ServeOptions.forcedStopExitCode` are new public names.
