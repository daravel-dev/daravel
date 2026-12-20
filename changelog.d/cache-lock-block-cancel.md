### Changed

- `Cache.lock().block()` under a cancelled `CancellationToken` (a queued job past its `timeout`, for one) stops waiting within about 10 ms with `OperationCancelledException` instead of waiting out its own timeout, and does not take the lock, giving back one acquired as the token was cancelled; a callback already running is left to finish (#157).
