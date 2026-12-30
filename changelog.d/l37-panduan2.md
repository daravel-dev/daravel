### Upgrade notes

- `serve --embed-scheduler` (`SERVER_EMBED_SCHEDULER=true`) refuses to start with `QUEUE_CONNECTION=memory`, as `--embed-queue` and several isolates do: a job that the schedule dispatched waited in the scheduler's isolate, where no worker takes it, and was lost at the next restart without a word. Use the `database` or `redis` queue. It refuses `QUEUE_UNIQUE_LOCK_STORE=memory` too: the scheduler and the server would each dispatch a unique job. `process`, the default, is shared by them.

### Fixed

- With `APP_PROCESSES` or `SERVER_SWAP=true`, a name in `SERVER_EMBED_WORKERS` that nothing registered stops the start with the configuration error, as with one process. Each server process refused it by itself, and the supervisor started them again until it gave up.

- `dartisan doctor` warns when `.env.{APP_ENV}.encrypted`, as `env:encrypt --env=production` writes it, has no key: the server would start without the values in it. Only `.env.encrypted` was looked at.
- The global `dartisan` takes `--no-color` and `--ansi` before the command inside a project too: `dartisan --no-color new blog` and `dartisan --no-color upgrade` went to the project's CLI. `make:e2e` runs without compiling the application, as the other generators do.
- `TestRedis` keeps to `SET … XX`: `Cache.replace` of a key that is not there wrote it and answered `true` in a test, where Redis answers `false`.
