### Fixed

- `dartisan doctor --live --url` with `localhost` connects to the loopback addresses it checked the name resolves to, over https too, instead of letting the HTTP client look the name up again (#942).
- `dartisan doctor --live` prints a target URL without its user info, and without a trailing `?` (#942).
- The live diagnosis cuts readiness, pool and queue errors to their first line and 300 characters after redacting them, as it does the recent errors of each worker (#942).
