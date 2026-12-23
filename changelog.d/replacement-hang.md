### Changed

- A process of `APP_PROCESSES` that is started again and does not listen within `SERVER_READY_TIMEOUT` (its boot hangs) is stopped as by `SIGTERM`, and killed only when it still runs after `SHUTDOWN_TIMEOUT`; it was killed at once, so a boot that was only slow could not release what it held. The next try can therefore come later, by up to `SHUTDOWN_TIMEOUT` and two seconds. On Windows, which has no such signal, it is still killed at once.
- The wait before the next try grows with each start in a row that did not listen: 1, 2, 4 seconds, up to 32. It stayed at one or two seconds when each start took its whole `SERVER_READY_TIMEOUT` (`30s`), since only the crashes of the last minute counted.

### Fixed

- `SERVER_MEMORY_RESTART_PERCENT` with `APP_PROCESSES`: when the process that replaces another hangs in its boot, the server goes on reading its memory. It read nothing until that process listened, so it neither warned nor said that the memory was down again, and logged the same error at every `SERVER_READY_TIMEOUT`. No other process is taken away meanwhile, and the log says so once, with the reason: `no restart: process 1 exited and does not listen again yet`.
- A process of `APP_PROCESSES` whose start ends only after a swap (`SIGHUP`) took over is killed when it does not stop within `SHUTDOWN_TIMEOUT`. It got the signal alone, and could run on beside the new release until the server stopped.
