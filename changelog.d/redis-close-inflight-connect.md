### Fixed

- `daravel_redis`: a command that was still connecting when the client closed (its first command, or the first after a dropped connection) got a live connection from the closed client, and that socket stayed open and kept the process from exiting after `Application.shutdown()`. The connection is now closed as soon as it opens, and the commands waiting for it fail with `RedisConnectionException('Client closed.')`. In a cluster, a command reading the slot map while the client closed could also connect to another node afterwards; it now fails the same way.
- `daravel_redis`: `subscribe()` on a closed client throws `RedisConnectionException('Client closed.')`; before, it opened a connection that nothing closed, which kept the process alive.
