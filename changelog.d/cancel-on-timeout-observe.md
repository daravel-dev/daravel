### Added

- A request that runs past its timeout (`HTTP_REQUEST_TIMEOUT`, or the route's `timeout`) is reported with what its work was waiting on. The client got its `503` before too, but the work ran on unseen, holding its database connection. Now a warning names the request, the route and the query's connection, transaction, host, lock, after-commit callback or sync job, and a second one says when that work ended. `http_request_timeouts_total{mode,waiting_on}` counts these requests and `http_request_overrun_seconds{mode}` records how long they ran on. Nothing is stopped: `HTTP_CANCEL_ON_TIMEOUT=observe`, the default and in this version the only value (#845).

### Upgrade notes

- A server whose requests run past their timeout logs two warnings for each of them, where it logged nothing about the work that ran on (#845).
- An environment that sets `HTTP_CANCEL_ON_TIMEOUT` to anything but `observe` no longer boots; the name had no meaning before (#845).
