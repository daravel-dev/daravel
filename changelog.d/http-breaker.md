### Added

- `Http.breaker(service: 'payments')` stops calling an external service that keeps failing: when at least 5 calls within a minute, and at least half of those that finished (`share:`), end in a connection error, a timeout or a 5xx answer, calls throw `HttpBreakerException` at once instead of each waiting for its timeout, until one call after a cool-down of 30 s gets an answer. Without a name it counts by host. `maxConcurrent:` also refuses calls while that many run. Uncaught, the exception is answered 503 with `Retry-After`. It is off unless a request asks for it, and each isolate counts for itself.
- `/metrics` shows `http_client_breaker_state{service,state}` and `http_client_breaker_refused_total{service,reason}`, and the log has a line for each change of a breaker's state.

### Upgrade notes

- New public names: `HttpBreakerException`, `Http.breaker`, `PendingRequest.breaker`.
