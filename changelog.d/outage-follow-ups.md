### Added

- `RedisUnavailableException`, a `RedisCommandException` for the error replies `LOADING`, `READONLY`, `MASTERDOWN` and `CLUSTERDOWN`: the server answered, and cannot serve now. It implements `CacheUnreachableException`, so the cache takes it for the outage a lost connection is.

### Changed

- Losing the store of a `redis` or `cache` session between its read and its save no longer fails every request with a 500 after its route ran. A request that changed its session gets 503 without a cookie, since the change is lost; one that did not gets its answer, with a warning in the log.
- After a failover behind one address (a managed service's primary endpoint, a proxy), the Redis client leaves a server that answers `READONLY` or `MASTERDOWN` and sends the command once more over a new connection, at most one a second; before, only with Sentinel, and otherwise every write failed until the connection dropped.

### Upgrade notes

- While Redis loads its data set after a restart, is a replica or has its cluster down, a cache read (`Cache.get`, `many`) is a miss, and `remember` and `flexible` compute without storing; they threw a `RedisCommandException` before. A cache pointed at a replica by mistake therefore shows in `Cache.put`, locks and the `cache` health check, no longer in `remember`.
- `CacheSessionHandler.write` and `destroy` throw a `ServiceUnavailableHttpException` with the error of the cache as its cause, where they threw that error; so do `session.regenerate(destroy: true)` and `invalidate()`. A `SessionHandler` of your own gets the rule above by throwing one from `write`; any other error of its `write` stays a 500.
- New public names: `RedisUnavailableException`, `Session.lostChanges`, `ServiceUnavailableHttpException.guard` (runs a callback and answers its error with 503), `HealthChecker(coordinator:)`.
- MCP endpoints no longer take an error of the default guard for a guest: whatever the guard throws is the answer (503 for a denylist or a session that cannot be read, 500 for another error).
- Teobiefy: `TeobiefySessions.find`, `establish` and `useNonce` throw a `ServiceUnavailableHttpException` when the cache fails, and so does `TeobiefyProfiles.decodeRequest` when the replay store does; a client that takes any answer but 409 for final should repeat a 503.
- With `APP_MAINTENANCE_DRIVER=cache` on a `redis`, `tiered` or `file` store that cannot be read, the guide's rule now holds: a server keeps the state it read last, and one that starts during the outage answers 503 until it can read the store; before, both answered as up.

### Fixed

- A connection to Redis that dropped while `remember` or `flexible` computed a value left the lock of the key behind, and for up to 10 seconds after Redis was back every caller of that key waited for it. The lock is given back once Redis answers.
- A readiness check that is not critical "passed once" per isolate, so with several isolates `/up/ready` went back and forth between 200 and 503 during an outage of Redis, by the isolate that answered: one that no probe had reached before the outage, or that was started during it, failed. The isolates of a server share it now. And until such a check has passed it is reported as critical (no `"critical": false`, `critical="true"` in `health_check_up`), so `dartisan doctor --live` shows an error when `/up/ready` answers 503.
- The `file` cache store counted again from zero when it could not read an entry that is there (no file descriptor left, a share that is gone): `increment`, `add` and `touch` throw now and leave it. With `CACHE_LIMITER=file`, `RateLimiter.attempts`, `tooManyAttempts` and `availableIn` throw as with the other stores, instead of answering that nobody has used the limit (#1041).
- The dashboards (Horizon, Pulse, Reverb, the log viewer) answered 403 and logged an error on each request while the session or the denylist of the user could not be read; they answer 503 now (#1041).
- An MCP endpoint whose session store is down answered 404, "the session has ended", and the client started a new one; it is 503 now, and the session goes on once the store is back. Messages queued for a `GET` stream are no longer skipped as expired during the outage. And a signed-in user whom the guard could not check, because its session or denylist was down, was taken for a guest: refused with 403, or given a session bound to nobody. That is 503 too (#1041).
- Teobiefy read a cache that is down as a session that is not there, so every client was told 409, threw its keys away and asked for a handshake, which failed with a 500; and a sealed body whose nonce could not be kept was a 406. All of these are 503 now, and the session works again once the cache is back. A cache that is read but takes no writes no longer fails a request over renewing its session.
- Logging out a JWT (`JwtGuard.invalidate`) while the store of the denylist does not take the revocation was a 500; it is a 503 now, since the token still works and the client should try again. `CacheJwtDenylist.add` throws a `ServiceUnavailableHttpException` with the store's error as its cause.
- A Redis that was loading its data set after a restart failed every cached page with a 500, when the connection was back and the outage looked over. The same while a cluster was down.
- The `tiered` store gave up its copy in memory until the process restarted when `CLIENT TRACKING` met a Redis that was loading, and `Redis.events` ended its stream; both connect again.
- A Redis Cluster whose slot map was read while no node served slots stayed down for commands without a key (`PING`, so `/up/ready` too) after the cluster was back.
- Maintenance mode lifted itself while Redis was down (`APP_MAINTENANCE_DRIVER=cache` on `redis` or `tiered`; the `file` store did the same with an entry it could not read): the lost connection read as "no maintenance", so a site taken down for a migration served requests within a second. It stays down now, and `dartisan up` prints the error instead of `Application is already up.` (#1041).
