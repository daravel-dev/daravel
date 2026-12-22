### Added

- With `HTTP_CANCEL_ON_TIMEOUT=enforce`, an `Http` request that a handler waits for at its timeout is stopped: its connection closes and it is not tried again (#845).

### Upgrade notes

- Breaking: an `Http` request of a job that passes its `timeout` is stopped with `OperationCancelledException`, and so is one of an MCP tool call the client cancelled, or of any code under a cancelled `CancellationToken`. It ran to its own timeout before, and the code after it went on. The other side may have received the request: send an idempotency key where that matters, or run the call in `CancellationToken.uncancellable` (#845).
