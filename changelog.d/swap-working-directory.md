### Changed

- With `APP_PROCESSES`, a crash loop of one process no longer stops the server while another process still serves: the loop is logged as an error and the process is started again after 32 seconds. The server stops with exit code 1 when no other process answers.

### Fixed

- With `APP_PROCESSES`, a process of a new release (a swap with `SIGHUP`, and every restart after it) runs in the directory of that release. It ran in the one the server was started in: it read `.env` and served `public/` from the release before, and once a deploy had deleted that release no process could be started again, and the server stopped. A server started in a directory that does not hold its bundle keeps that directory. A process of a release whose `.env` names stores that the processes do not share (`CACHE_STORE=process`) refuses to start, so the swap is rolled back.
