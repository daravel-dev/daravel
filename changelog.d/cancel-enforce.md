### Added

- `HTTP_CANCEL_ON_TIMEOUT=enforce` cancels the work of a request that ran past its timeout: an open transaction rolls back at once and gives its connection back, a wait for a lock ends, a job of the `sync` queue fails, and the next query throws `OperationCancelledException`. After-commit callbacks, streams, `terminate()` and deferred callbacks are not touched. A handler reads the token as `request.cancellation` (#845).

### Changed

- A transaction whose job passed its `timeout`, or whose `CancellationToken` was cancelled in another way, rolls back at that moment. It rolled back when its body ended, and held its connection and row locks until then (#845).

### Upgrade notes

- New public names: `CancelOnTimeout`, `HttpKernel.cancelOnTimeout`, `Request.cancellation` (#845).
