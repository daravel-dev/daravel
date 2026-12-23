### Fixed

- On macOS too, of several calls of `Cache.forget` for one key of the `file` store at the same moment, one alone answers true, and of several requests that end one session of the `file` driver, one alone does. They go one after the other there now, as on Windows since 1.29.3, also between isolates and processes.
