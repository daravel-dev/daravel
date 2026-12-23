### Added

- `Session.isUnavailable`: whether the store of the sessions could not be read for this request, for a page that can do without its session.
- `CacheUnreachableException`: what a cache store throws when it cannot be reached; `RedisConnectionException` implements it. `Cache.remember` and `flexible` compute without a store that throws it, one of your own included.
- Health checks have a level: `LeveledHealthCheck` with `critical`, `CallbackHealthCheck(critical:)` and `CacheHealthCheck(critical:)`. One that is not critical fails `/up/ready` only until it passed once in that server; after that a failure is reported (`"critical": false`, `"status": "degraded"`) and the answer stays 200. The metric `health_check_up{check,critical,worker}` has what every check answered last, and `doctor --live` prints a warning for one that is not critical.
- `REDIS_HEALTH_CRITICAL` (`RedisConfig.healthCritical`): whether `/up/ready` fails while Redis is down. Unset, it does when requests are authenticated through Redis (sessions, or the denylist of a JWT guard).

### Upgrade notes

- Breaking: with `withRedis()` and neither sessions nor a JWT denylist in Redis, `/up/ready` answers 200 (`"status": "degraded"`) while Redis is down, where it answered 503 on every instance at once; so does the `cache` check of an application with `CACHE_STORE=redis` or `tiered`. An alert that watched for that 503 goes on `health_check_up` or on the log line `Readiness check [redis] failed`; `REDIS_HEALTH_CRITICAL=true` brings the 503 back. Your own checks stay critical.
- Breaking: while the store of the `redis` or `cache` session driver cannot be read, a request that reads or changes its session gets 503 at once, also when its visitor has no session cookie. In 1.30.0 it did when it asked for the user, logged out or had changed the session; another read saw an empty session, and a `POST` behind the CSRF check got 419. As in 1.30.0, a visitor with a remember cookie is known by it, and a login makes a new session once the store takes it. A logout after such a login in the same request is a 503 now, and the new login stands; in 1.30.0 it ended the new login. A page that must answer without its session asks `request.session.isUnavailable` first.
- A `SessionHandler` of your own whose store can be gone should throw a `ServiceUnavailableHttpException` from `read` to get the same: pages that never touch the session are served, the others answer 503. Any other error fails the request with a 500, as before.
- Breaking: an application whose sessions, or the denylist of a JWT guard, are on a Redis server of their own (a `RedisConfig` made in code): `/up/ready` answers 503 while that server is down too. It asked the `default` connection only.
- Breaking: `Cache.remember`, `rememberForever` and `flexible` no longer throw while Redis is down: they compute the value on every call, once at a time per isolate and without the lock across servers, so the database behind them gets that load. Code that relied on the exception to refuse work asks `Cache.lock`, which still throws.
- New public names: `CacheUnreachableException`, `LeveledHealthCheck`.

### Fixed

- `/up/ready` fails while a Redis server of its own that holds the sessions, or the denylist of a JWT guard (a `RedisConfig` made in code), is down. It asked the `default` connection only, and answered 200 while every request with a session got a 503.
- `Cache.remember`, `rememberForever` and `flexible` threw while Redis was down, though the guide promises that a read is a miss then: the lock, the write or its release failed. They now compute without the lock and without a write, and a store lost while they compute does not lose the value.
- On the `tiered` store, a read through `Cache.tags` threw while Redis was down, and a tag whose id could not be read was given a new one when the write after it got through, which forgot everything the tag held. Such a read is a miss now, and the tag keeps its id.
- A page of the `web` group that never touches the session is served to a visitor without a session cookie too while Redis (or the store of the `cache` driver) cannot be read; before, the save of the new session failed it with a 500.
