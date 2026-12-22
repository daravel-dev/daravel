### Added

- `CancellationToken.uncancellable(body)` runs clean-up that cancelled work must still do, such as deleting a row it half made (#845).
- `CancellationToken.unbroken(steps)` runs steps that belong together, such as capturing a payment and recording it: a cancel between two of them does not stop the rest, and work already cancelled does none. A transaction opened around it still rolls back at the cancel, and what the steps write to it is gone: open the transaction inside (#845).

### Changed

- A job of the `sync` queue is cancelled with the work that dispatched it when that work's `CancellationToken` is cancelled: its transaction rolls back, its next query throws, and it is recorded as failed. Its locks are given back (#845).

### Upgrade notes

- Breaking: a job past its `timeout` runs no further query. Its handler keeps running, as before, but its next query, `Cache.lock` or dispatch throws `OperationCancelledException`; before, only its transactions rolled back and a query outside one still wrote, beside the next attempt. The same holds for an MCP tool call the client cancelled, and for any code run under a cancelled `CancellationToken`. Wrap clean-up that needs a query in `CancellationToken.uncancellable` (#845).
- `OperationCancelledException` now says "its next step did not run" where it said "nothing was committed", since queries before the cancel may have been (#845).
- New public names: `CancellationToken.uncancellable` and `CancellationToken.unbroken` (#845).
