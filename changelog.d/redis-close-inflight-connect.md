### Added

- `daravel_redis`: `RedisConnection.open()` takes `connected`, called with the connection as soon as its socket is open, before `AUTH` and `SELECT`; closing it there ends the handshake at once. When the callback throws, or the connection is closed before `open()` returns, `open()` fails (with `RedisConnectionException('Connection closed.')` in the second case) and leaves no socket open.

### Fixed

- `daravel_redis`: a command that was still connecting when the client closed (its first command, or the first after a dropped connection) got a live connection from the closed client, and that socket stayed open and kept the process from exiting after `Application.shutdown()`. `close()` now ends every connection of the client from the moment its socket is open, a handshake still waiting for its `AUTH`, `SELECT` or `ROLE` reply included (with `REDIS_COMMAND_TIMEOUT=0` it waited for ever), and closes a socket that connects after it as soon as it does; the commands waiting for them fail with `RedisConnectionException('Client closed.')`. In a cluster, a command reading the slot map while the client closed could also connect to another node afterwards; it now fails the same way.
- `daravel_redis`: with Sentinel, `close()` during the search for the master went on to ask each remaining Sentinel and then connected to the master; it now ends the Sentinel being asked and dials no other server.
- `daravel_redis`: a subscription whose `SUBSCRIBE` the server did not confirm in time left that connection open when it tried again, and `cancel()` (or the client's `close()`) stopped neither the wait for that confirmation (up to `REDIS_CONNECT_TIMEOUT`) nor the pause before the next try (up to five seconds); both kept the process alive after shutdown.
- `daravel_redis`: `RedisBroadcastRelay.start()` on a client closed meanwhile failed with its heartbeat timer left running, which kept the process alive; it now fails before starting the heartbeat.
- `daravel_redis`: `close()` of a cluster client failed with a `ConcurrentModificationError`, leaving the remaining nodes and their connections open, when a slot map read that was in flight ended during it and dropped a node. It now closes every node.

### Upgrade notes

- Breaking: `daravel_redis`: `subscribe()` on a closed `RedisClient` throws `RedisConnectionException('Client closed.')`; before, it returned a subscription whose connection nothing closed, which kept the process alive. Check `isClosed` before subscribing, or catch `RedisConnectionException`.
- Breaking: `daravel_redis`: a connection from `RedisNodeClient.connect()` is now closed with the client (`close()`), as one from `dedicated()` already was; before, it stayed open after the client closed. To keep a connection past the client's life, open it with `RedisConnection.open()` directly, or keep the client open while you use it.
