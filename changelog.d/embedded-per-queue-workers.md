### Added

- `SERVER_EMBED_QUEUE_WORKERS` runs several embedded queue workers, each in its own isolate, so one long job no longer holds back every queue (#493). Groups are separated by `;`, each the queues of its workers in the order they are worked, with `*N` for N workers: `webhooks,messages;media*2` is one worker on `webhooks` then `messages`, and two on `media`, as Supervisor programs of `queue:work --queue=...` would run them. It takes effect with `SERVER_EMBED_QUEUE=true` (or `serve --embed-queue`) and replaces `SERVER_EMBED_QUEUES` while it names a group. Each worker (`queue:1`, `queue:2`, ...) is started again and backed off on its own, all of them stop within the one `SHUTDOWN_TIMEOUT` of the drain, and each counts as an embedded isolate in the budget that sizes `APP_ISOLATES=auto` and the default `HASH_CONCURRENCY`, and in the connection pool line of `dartisan doctor` (each opens a pool of `DB_POOL_SIZE` connections). The processes of `APP_PROCESSES` are handed it. A group without a queue, or a count outside 1 to 64, keeps `serve` from starting. `dartisan doctor` reads its queues, and suggests one more group for a queue whose jobs nobody takes.
- `EmbeddedQueueWorkers` (`parse`, `queues`, `processes`), `ServeOptions.embedQueueWorkers`, `ServeOptions.embeddedQueueIsolates` and the `queueWorkers` parameter of `EmbeddedWorkers`.

### Changed

- The server logs a warning when `SERVER_EMBED_QUEUE_WORKERS` is set but the embedded queue worker is off.
- The warning for an embedded isolate killed at the end of the shutdown timeout names it (`Embedded queue:2 isolate did not stop in time; killing it.`).
