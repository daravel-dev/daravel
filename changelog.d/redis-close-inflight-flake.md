### Fixed

- A Redis connection (daravel_redis) that the server resets once the connection has written, or that fails to write, fails what waits on it as before, and no longer also leaks the `SocketException` (`Connection reset by peer`, `Broken pipe`) as an uncaught error: a `RedisClient` logged it as a failed detached task, and a `RedisConnection` opened directly left it to the zone (#893).
