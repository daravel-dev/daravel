# Changelog

## 1.38.0

- Version aligned with Daravel 1.38.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.38.0/CHANGELOG.md#1380).

## 1.37.0

- Version aligned with Daravel 1.37.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.37.0/CHANGELOG.md#1370).

## 1.36.2

- Version aligned with Daravel 1.36.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.2/CHANGELOG.md#1362).

## 1.36.1

- Version aligned with Daravel 1.36.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.1/CHANGELOG.md#1361).

## 1.36.0

- Version aligned with Daravel 1.36.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.36.0/CHANGELOG.md#1360).

## 1.35.0

- Version aligned with Daravel 1.35.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.35.0/CHANGELOG.md#1350).

## 1.34.1

- Version aligned with Daravel 1.34.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.34.1/CHANGELOG.md#1341).

## 1.34.0

- Version aligned with Daravel 1.34.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.34.0/CHANGELOG.md#1340).

## 1.33.1

- Version aligned with Daravel 1.33.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.33.1/CHANGELOG.md#1331).

## 1.33.0

- Version aligned with Daravel 1.33.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.33.0/CHANGELOG.md#1330).

## 1.32.1

- Version aligned with Daravel 1.32.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.32.1/CHANGELOG.md#1321).

## 1.32.0

- Version aligned with Daravel 1.32.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.32.0/CHANGELOG.md#1320).

## 1.31.0

- Version aligned with Daravel 1.31.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/v1.31.0/CHANGELOG.md#1310).

## 1.30.0

- Version aligned with Daravel 1.30.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.30.0-rc.1

- Version aligned with Daravel 1.30.0-rc.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.3

- Version aligned with Daravel 1.29.3; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.2

- Version aligned with Daravel 1.29.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.1

- Version aligned with Daravel 1.29.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.0

- Version aligned with Daravel 1.29.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.0-rc.4

- Version aligned with Daravel 1.29.0-rc.4; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.0-rc.3

- Version aligned with Daravel 1.29.0-rc.3; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.0-rc.2

- Version aligned with Daravel 1.29.0-rc.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.29.0-rc.1

- Version aligned with Daravel 1.29.0-rc.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.28.2

- Version aligned with Daravel 1.28.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.28.1

- Version aligned with Daravel 1.28.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.28.0

- Version aligned with Daravel 1.28.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.15

A patch; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

- A lock whose `SET NX` a server that hangs had not run yet when the command timeout came is no longer left taken: `RedisStore.acquireLock` sends a release for its owner behind the `SET` on the same connection before the connection is given up. The release removes the lock only when it is held for that owner and the time it has left lies between the TTL asked for and that TTL less the time the `SET` waited (and 51 ms); in every other state it does nothing. The caller gets the same exception as before.
- `RedisClient.command` and `RedisConnection.send` take `undo:`, a function that returns a command the server is to run after the one sent when a timeout or `close()` closes the connection before its reply has come. Closing a connection on which such a command still waits for its reply ends the writing side first and waits for the server to close its side, for at most `RedisConnection.undoCloseTimeout` (1 s); a connection without such a command is closed as before.
- New public name: `RedisUndo`.

## 1.27.14

- Version aligned with Daravel 1.27.14; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.13

- Version aligned with Daravel 1.27.13; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.12

- Version aligned with Daravel 1.27.12; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.11

- Version aligned with Daravel 1.27.11; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.10

- Version aligned with Daravel 1.27.10; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.9

- Version aligned with Daravel 1.27.9; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.8

- Version aligned with Daravel 1.27.8; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.7

- Version aligned with Daravel 1.27.7; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.6

- Version aligned with Daravel 1.27.6; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.5

- A malformed `Last-Event-ID` header is treated by `RedisEventStream.listen` and `since(request)` as no header; before, that connection received no events and every event logged an error. Stream ids are compared without `int.parse` (`RedisEventStream.isStreamId`, `streamIdAfter`), and an event's error goes to its own listener (since 1.12.0). See the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.4

- Version aligned with Daravel 1.27.4; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.3

- Version aligned with Daravel 1.27.3; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.2

- Version aligned with Daravel 1.27.2; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.1

- Version aligned with Daravel 1.27.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.27.0

- Version aligned with Daravel 1.27.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.26.0

- Version aligned with Daravel 1.26.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.25.0

- Version aligned with Daravel 1.25.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.24.1

- Version aligned with Daravel 1.24.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.24.0

- Version aligned with Daravel 1.24.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.23.1

- Version aligned with Daravel 1.23.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.23.0

- Version aligned with Daravel 1.23.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.22.0

- Version aligned with Daravel 1.22.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.21.1

- Version aligned with Daravel 1.21.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.21.0

- Version aligned with Daravel 1.21.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.20.1

- Version aligned with Daravel 1.20.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.20.0

- Version aligned with Daravel 1.20.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.19.1

- Version aligned with Daravel 1.19.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.19.0

- Version aligned with Daravel 1.19.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.18.1

- Version aligned with Daravel 1.18.1; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.18.0

- Version aligned with Daravel 1.18.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.17.0

- Version aligned with Daravel 1.17.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.16.0

- Version aligned with Daravel 1.16.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.15.0

- Version aligned with Daravel 1.15.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.14.0

- Version aligned with Daravel 1.14.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.13.0

- Version aligned with Daravel 1.13.0; see the [changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).

## 1.12.0

- First release: `withRedis()`, a RESP client (`RedisClient`, `RedisScript`, Pub/Sub), `RedisStore` (cache, Laravel-compatible locks, one-script rate limits), `RedisQueue` (`BLPOP` wake-up), broadcasting between servers (`RedisBroadcastRelay`, `RedisChannelState`), the `Redis` facade and a `redis` readiness check.
- Sentinel (`RedisMode.sentinel`, `redis+sentinel://`: master discovery, `ROLE` check, `READONLY` resent after a failover) and Redis Cluster (`RedisClusterClient`, `redis+cluster://`: slot map, `MOVED`, `ASK`, `TRYAGAIN`, keys of several slots split for `MGET`/`DEL`/`UNLINK`/`EXISTS`/`TOUCH`, `SCAN` on every master); `redisHashSlot`; `RedisClient.pipeline`, `scan`, `stats`.
- `TieredStore` (`CACHE_STORE=tiered`): an L1 per isolate kept exact by `CLIENT TRACKING ... BCAST` (`RedisInvalidations`), on one server or a cluster.
- `RedisQueueEngine.stream` (`QUEUE_REDIS_ENGINE=stream`): a stream with a consumer group, `XAUTOCLAIM` for jobs whose worker died.
- `RedisSerializer.php` (`REDIS_SERIALIZER=php`) and `PhpSerializer`: cached values as Laravel's `serialize()`, read either way.
- `RateCounterStore` on `RedisStore`: `Limit.slidingWindow()` and `Limit.gcra()`, one script each on the server's clock.
- `redisCommands` (`package:daravel_redis/commands.dart`): `redis:ping`, `redis:stats`, `redis:keys-audit`, `redis:cli` (read-only unless `--write`), `redis:inspect` with the MCP tool `redis_inspect`, `cache:prune-stale-tags`.
- `RedisStore.tags` (`RedisTaggedCacheStore`, Laravel 12's keys and tag lists) and `flushStaleTags`; `TieredStore` tags with tag ids.
- `Redis.throttle` and `Redis.funnel` (`RedisDurationLimiter`, `RedisConcurrencyLimiter`, `LimiterTimeoutException`), Laravel's scripts and keys.
- Sharded Pub/Sub: `publish(..., sharded: true)`, `subscribe([...], sharded: true)`, following its slot in a cluster.
- `Redis.events(channel)` (`RedisEventStream`): server-sent events kept in a stream, resumed from `Last-Event-ID`.
