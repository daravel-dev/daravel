### Fixed

- `SERVER_MEMORY_RESTART_PERCENT` with `APP_PROCESSES`: while the process that replaces another hangs in its boot, the log says once why no other is taken away (`no restart: process 1 exited and does not listen again yet`). When the others held less than half of the memory, it said by turns that and `the server itself holds less than half of it`, two warnings at each try.
- `SERVER_MEMORY_RESTART_PERCENT` with `APP_PROCESSES`: a process that was replaced and listens again is no longer reported as one that `does not listen again yet`. The memory could be read a moment before the server itself had noticed.
