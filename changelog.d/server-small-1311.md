### Fixed

- With `APP_PROCESSES` and `LOG_CHANNEL=daily` (or a `stack` with `daily`), the supervisor writes its own lines in the release that serves after a swap. It went on in the release it was started in, and made the directory of a deleted one again at the next day.
