### Fixed

- A hook `RemoteCoordinatorChannel.onShortCircuit` that throws keeps no refused call from its end, and the refusals after it are told too; the error goes where the errors of the other hooks go.
- A server with processes of its own (`APP_PROCESSES`, `SERVER_SWAP`) whose `storage` directory cannot be written as it starts looks for it again every minute, and can be asked with `serve:swap` once it is back. It had no report for as long as it ran.
- A queue worker whose cache store of `queue:restart` and `queue:pause` takes a call and never answers waits ten seconds for it, and goes on; it took no further job and did not stop when told to. A queue that it knew as paused stays paused while the store cannot be read, where a store that failed set its jobs going.
- `daravel_redis`: a queue worker that was told to stop while it waited left the timer of that wait behind, and one that was told so as the wait began opened a connection for it that nobody closed: a program that runs a `QueueWorker` of its own stayed until `--sleep` had passed, or for good.
- `Response.json(phpCompatible: true)`, `Response.encodePhpJson` and `streamJson(phpCompatible: true)` write a map whose keys are no text as `Response.json` does (`{"1":"Ana"}`), where they threw a `JsonUnsupportedObjectError`.
