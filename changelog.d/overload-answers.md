### Changed

- A request that found no free database connection within `DB_CONNECT_TIMEOUT` (`PoolExhaustedException`) is answered as load shedding answers, `503` with `Retry-After`, `Cache-Control: no-store` and `{"message": "Service Unavailable"}`, instead of `500 {"message": "Server Error"}`, also with `APP_DEBUG=true` and when a package's `TransactionFailure` wraps it. The default log line is written once a second at most, with the number of the ones left out in between as `suppressed`. The exception is a `QueryException` as before: a `catch`, a renderer or a reporter for either type sees every one of them, and jobs and commands are not affected.
- `Retry-After` of a refused request is 1, 2 or 3 seconds instead of always 1, so the clients refused in one second do not all come back in the same later second: load shedding (`HTTP_MAX_IN_FLIGHT`, `HTTP_MAX_QUEUE_DELAY`), a full hashing queue (`HashingSaturatedException`) and the media library's full conversion queue (`ConversionQueueFullException`).

### Upgrade notes

- An alert or a client that counts `500` answers no longer sees an exhausted database pool there: it is a `503` now. A monitor or test that expects `Retry-After: 1` exactly has to accept 1 to 3.
