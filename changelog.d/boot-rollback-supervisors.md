### Added

- `SERVER_READY_TIMEOUT` (`30s`) sets how long a worker isolate, or a process of `APP_PROCESSES`, may take to boot and be ready: at the start of a server, after a restart and in a swap (`SIGHUP`). It was 30 seconds with no setting (`ServeOptions.readyTimeout` in code only), so an application whose providers do slow work at boot could not start with several isolates, which 1.30 made the default. The error of a worker that is not ready in time names the setting. A value that is not a duration, or is not longer than 0, is refused when the server starts (#1014).

### Changed

- `APP_ISOLATES=auto`, which an unset `APP_ISOLATES` is for a server, counts the memory of the machine (`MemTotal` on Linux) when the process has no memory limit or a larger one: a virtual machine with 8 processors and 1 GiB started eight HTTP isolates and now starts three. The line that says what held the number reads `held to 3 by 980 MiB of memory` (`by the 1 GiB memory limit` before) (#1013).
- `maxCrashesPerMinute` means the same in `ProcessSupervisor` (`APP_PROCESSES`) as in `Supervisor` (`APP_ISOLATES`): crash N of a minute stops the server with exit code 1 (see Upgrade notes), and a process that crashed is started again after 1, 2, 4 and 8 seconds, at most 32, as a worker isolate is, where it was 1, 2, 3 and 4 (#994).

### Upgrade notes

- **A server without `APP_ISOLATES` (or with `auto`) can start fewer HTTP isolates**: on Linux with less than about 2 GiB of memory (for each process of `APP_PROCESSES`) and more processors than it has 256 MiB for, and in a container on a cgroup v1 host, whose limits were not read. There the defaults that count processors (`HASH_CONCURRENCY`, `Concurrency.maxWorkers`, `REVERB_SERVER_ISOLATES`) follow the CPU quota as well. A number you set stays, and `dartisan doctor` shows the line a server logs. `usableMemory` is the memory of the machine where it was null for a process without a memory limit on Linux; `ServerSizing.memory` likewise.
- `Supervisor.rollingRestart()` without `readyTimeout` (what `reverb:restart` does) waits for each replacement as long as the server's own ready timeout (`ServeOptions.readyTimeout`, `SERVER_READY_TIMEOUT`), where it always waited 30 seconds; its parameter is now a `Duration?`. The two are the same unless you set one.
- Breaking: a server of `APP_PROCESSES` gives up one crash earlier: when 5 of its processes have exited unexpectedly within a minute, counted over all of them, it stops with exit code 1, where it did at the sixth. A `ProcessSupervisor(maxCrashesPerMinute: N)` of your own stops at crash N, not N + 1: pass N + 1 to keep what it did. With five processes or more, one failure that ends them all at once is now enough, so run the server under a process manager that starts it again (systemd, a container's restart policy). The processes that a swap (`SIGHUP`) replaces are not counted, as before.

### Fixed

- `APP_ISOLATES=auto`, `usableProcessors`, `usableMemory` and `dartisan doctor --live` read the CPU quota and the memory limit of cgroup v1 too: a container held to 1 CPU and 512 MiB on a cgroup v1 host with 16 processors started eight HTTP isolates (#1013).
