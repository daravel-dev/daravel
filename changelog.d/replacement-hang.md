### Changed

- A process of `APP_PROCESSES` that is started again and does not listen within `SERVER_READY_TIMEOUT` (its boot hangs) is stopped as by `SIGTERM`, and killed only when it still runs after `SHUTDOWN_TIMEOUT`; it was killed at once, so a boot that was only slow could not release what it held. The next try can therefore come later, by up to `SHUTDOWN_TIMEOUT` and two seconds. On Windows, which has no such signal, it is still killed at once.
- The wait before the next try grows with each start in a row that did not listen: 1, 2, 4 seconds, up to 32. It stayed at one or two seconds with a `SERVER_READY_TIMEOUT` of `30s`, since the crashes of the last minute alone counted.

### Fixed

- `SERVER_MEMORY_RESTART_PERCENT` with `APP_PROCESSES`: when the process that replaces another hangs in its boot, the server goes on reading its memory. It read nothing until that process listened, so it neither warned nor said that the memory was down again, and logged the same error at every `SERVER_READY_TIMEOUT`. No other process is taken away meanwhile, which is logged once as `no restart`.
- A process of `APP_PROCESSES` whose start ends only after a swap (`SIGHUP`) took over is killed when it does not stop within `SHUTDOWN_TIMEOUT`. It got the signal alone, and could run on beside the new release until the server stopped.
