### Upgrade notes

- Breaking: a request other than a `GET`, `HEAD` or `OPTIONS` that changed its session, and whose session cannot be saved because the store of the `redis` or `cache` driver is gone, is a `500` without `Retry-After`. It was a `503` with it for Redis, though the route had run and what it wrote was saved: a client that sent the request again wrote it twice. This is what the `database` driver does, and it holds for a cache store or a session handler of the application's own. An alert or a client that waits for the `503` of such a request has to know the `500`.
- `ExceptionHandler.hasRunAttribute` also makes a `503` that is thrown after the route has run a `500`, not only an outage.
