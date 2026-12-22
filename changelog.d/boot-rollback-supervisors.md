### Added

- `SERVER_READY_TIMEOUT` (`30s`) sets how long a worker isolate, or a process of `APP_PROCESSES`, may take to boot and be ready: at the start of a server, after a restart and in a swap (`SIGHUP`). It was 30 seconds with no setting (`ServeOptions.readyTimeout` in code only), so an application whose providers do slow work at boot could not start with several isolates, which 1.30 made the default. The error of a worker that is not ready in time names the setting. A value that is not a duration, or is not longer than 0, is refused when the server starts (#1014).

### Changed

- `maxCrashesPerMinute` means the same in `ProcessSupervisor` (`APP_PROCESSES`) as in `Supervisor` (`APP_ISOLATES`): crash N of a minute stops the server with exit code 1 (see Upgrade notes), and a process that crashed is started again after 1, 2, 4 and 8 seconds, at most 32, as a worker isolate is, where it was 1, 2, 3 and 4 (#994).

### Upgrade notes

- `Supervisor.rollingRestart()` without `readyTimeout` (what `reverb:restart` does) waits for each replacement as long as the server's own ready timeout (`ServeOptions.readyTimeout`, `SERVER_READY_TIMEOUT`), where it always waited 30 seconds; its parameter is now a `Duration?`. The two are the same unless you set one.
- Breaking: a server of `APP_PROCESSES` gives up one crash earlier: when 5 of its processes have exited unexpectedly within a minute, counted over all of them, it stops with exit code 1, where it did at the sixth. A `ProcessSupervisor(maxCrashesPerMinute: N)` of your own stops at crash N, not N + 1: pass N + 1 to keep what it did. With five processes or more, one failure that ends them all at once is now enough, so run the server under a process manager that starts it again (systemd, a container's restart policy). The processes that a swap (`SIGHUP`) replaces are not counted, as before.
