### Upgrade notes

- While the store of a session cannot be read, with `SESSION_DRIVER=redis`, or `cache` on the `redis`, `tiered` or `file` store (Redis is down, a file cannot be read), a request with a session cookie is answered with 503 where it asks a session guard for the user (`auth`, `Auth.user()`, `Auth.check()`, a feature flag, an MCP request), logs out, calls `session.invalidate()`, or changed its session. A page that does none of these is served, writes nothing and sets no session or `XSRF-TOKEN` cookie, so its visitor is still logged in afterwards. Before, such a request ran without a user and failed with a 500 when the session was saved, or got a new, empty session if the store was back by then. Every call that changes the session counts, also `forget`, `pull`, `flush` and `regenerate`. A login makes a new session as before, whose cookie takes the place of the old one. With `SESSION_DRIVER=database`, and `cache` on the `database` store, such a request fails with a 500, as before. A visitor without a session cookie is a guest as before, and one with a remember cookie is known by it.
- `CacheSessionHandler.read` throws a `ServiceUnavailableHttpException` then, where it answered null. A `SessionHandler` of your own that throws one from `read` gets the same treatment; any other error fails the request, as before.

### Fixed

- daravel_session: a session that cannot be read is not taken for a missing one, with the `redis` driver and `cache` on the `redis`, `tiered` or `file` store, and with the `file` driver when the directory of the sessions cannot be entered (a 500).
- A guard asked for the user before the session has started (`Auth.id()` in a global middleware) is asked again once it has. It answered "nobody" for the rest of the request, so a user logged in by session was a guest there.
- The `file` cache store implements `StrictReadCacheStore`, as in 1.30, and `Cache.replace` on it reports a file that cannot be read instead of answering false.
