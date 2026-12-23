### Fixed

- `dartisan doctor` asks the server which cache stores it refuses with `APP_CLUSTERED=true` and with `APP_PROCESSES` above 1, instead of keeping a list of its own. A shared store of your own (`withCacheStore`) with the name of a built-in one is no longer an error where `serve` starts. `array`, which `serve` refuses, is an error now.
- `dartisan doctor` reports these as errors, as `serve` refuses to start: stores that the processes of `APP_PROCESSES` do not share, also without `--production`; an in-memory SQLite database with an embedded queue worker or scheduler and one isolate; and a name in `SERVER_EMBED_WORKERS` that nothing registered.
- `dartisan doctor` notes what `serve` warns of with `APP_PROCESSES` above 1: a cache store of your own called `file` that each isolate keeps for itself.
- `dartisan doctor` with `APP_ENV=production` no longer warns that a JWT denylist is forgotten when it is in a shared store of your own called `memory` or `process`.

### Upgrade notes

- Breaking: `dartisan doctor` can fail in a pipeline where it passed: an error ends it with exit code 1. The new errors are settings with which `serve` does not start either: with `APP_PROCESSES` above 1, `CACHE_STORE`, `CACHE_LIMITER` or `QUEUE_UNIQUE_LOCK_STORE` in `array`, and, now also without `--production`, in any store that the processes do not share (an unset `CACHE_LIMITER` is `process`); `DB_DATABASE=:memory:` on SQLite with `SERVER_EMBED_QUEUE` or `SERVER_EMBED_SCHEDULER`; and a name in `SERVER_EMBED_WORKERS` that the application does not register. On a host that only runs `queue:work` or the scheduler, with the `.env` of the servers, doctor looks at the server's settings too: run it where the server runs, or set those that this host does not use in the environment of the command, which comes before `.env` (`APP_PROCESSES=1 SERVER_EMBED_WORKERS= dartisan doctor`). The store of an `.idempotent()` route, new in this release, is held to the same rule.
