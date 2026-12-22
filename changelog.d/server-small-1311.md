### Fixed

- A request answered with 503 because the application is down for maintenance (`dartisan down`) is no longer logged as the error "Unhandled exception while handling …" with a stack trace. A reporter of your own hears of it as before.
- With `APP_PROCESSES` and `LOG_CHANNEL=daily` (or a `stack` with `daily`), the supervisor writes its own lines in the release that serves after a swap. It went on in the release it was started in, and made the directory of a deleted one again at the next day.
