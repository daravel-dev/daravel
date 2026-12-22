### Upgrade notes

- While the store of a `redis` or `cache` session cannot be read (Redis is down, a file of the `file` cache store cannot be read), a request with a session cookie is answered with 503 where it asks a session guard for the user (`auth`, `Auth.user()`, `Auth.check()`, a feature flag, an MCP request), logs out, calls `session.invalidate()`, or changed its session. A page that does none of these is served, writes nothing and sets no session or `XSRF-TOKEN` cookie, so its visitor is still logged in afterwards. Before, such a request ran without a user and failed with a 500 when the session was saved, or got a new, empty session if the store was back by then. A visitor without a session cookie is a guest as before, and one with a remember cookie is known by it.
- `CacheSessionHandler.read` throws a `ServiceUnavailableHttpException` then, where it answered null. A `SessionHandler` of your own that throws one from `read` gets the same treatment; any other error fails the request, as before.

### Fixed

- daravel_session: a session that cannot be read is not taken for a missing one, with the `redis` and `cache` drivers, and with the `file` driver when the directory of the sessions cannot be entered (a 500).
- The `file` cache store implements `StrictReadCacheStore`, as in 1.30, and `Cache.replace` on it reports a file that cannot be read instead of answering false.
