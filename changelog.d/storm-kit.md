### Added

- `Storm` of `daravel_test`: what an application answers while something it needs fails, in a normal test, without Docker, and undone at the end of the test. `Storm.redisDown` (a port that refuses, drops connections or never answers), `Storm.slowDatabase`, `Storm.exhaustedPool` (on SQLite too) and `Storm.hungUpstream` ([Testing](docs/guide/testing.md#when-something-fails)).
- `TestRedis` of `daravel_test`: a small Redis in the test's process for the cache, its locks, sessions, the JWT denylist and `throttle`.
- `DatabaseManager.obstruct` and `HttpClientFactory.divert`, which `Storm` stands on, for a test that needs another failure.

### Upgrade notes

- New public names: `Storm`, `TestRedis`, `RedisOutage` (`daravel_test`) and `DatabaseObstacle` (`daravel`).
