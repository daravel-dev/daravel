### Fixed

- `dartisan doctor` asks the server which cache stores it refuses with `APP_CLUSTERED=true` and with `APP_PROCESSES` above 1, instead of keeping a list of its own. A shared store of your own (`withCacheStore`) with the name of a built-in one is no longer an error where `serve` starts. `array` and the stores that `idempotent(store:)` names, which `serve` refuses, are an error now.
- `dartisan doctor` reports these as errors, as `serve` refuses to start: stores that the processes of `APP_PROCESSES` do not share, also without `--production`; an in-memory SQLite database with an embedded queue worker or scheduler and one isolate; and a name in `SERVER_EMBED_WORKERS` that nothing registered.
- `dartisan doctor` notes what `serve` warns of with `APP_PROCESSES` above 1: a cache store of your own called `file` that each isolate keeps for itself.
- `dartisan doctor` with `APP_ENV=production` no longer warns that a JWT denylist or the answers of idempotent routes are forgotten when they are in a shared store of your own called `memory` or `process`.
