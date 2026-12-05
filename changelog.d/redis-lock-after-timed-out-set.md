### Fixed

- `daravel_redis`: a lock whose `SET NX` got no reply before the command timeout (a Redis or Valkey server that hangs or is paused) is no longer left taken (#564). The command had been sent, so the server ran it when it went on, for a caller that had been told `RedisConnectionException`: nobody held the lock, and nobody else got it until its TTL. `RedisStore.acquireLock` now sends a release for its owner behind the `SET` on the same connection before the connection is given up, so the server runs one right after the other; the release does nothing when the `SET` took nothing or the lock is someone else's. This also covers an acquire that was waiting when the timeout of another command closed the shared connection (it fails with `Connection closed.`). The caller gets the same exception as before.

### Added

- `daravel_redis`: `RedisClient.command` and `RedisConnection.send` take `undo:`, a command the server is to run right after the one sent when the connection is closed from this side before its reply has come (a timeout, or `close()`). It is not sent for a command that was not written yet, nor when the server closed the connection. `RedisConnection.undoCloseTimeout` (1 s) is how long such a close waits for the server to close its side.

### Changed

- `daravel_redis`: closing a connection on which a command sent with `undo:` still waits for its reply (only `RedisStore.acquireLock` sends one) ends the writing side first and reads what the server still sends until the server closes its side, for at most one second, where it destroyed the socket at once; a connection without such a command is closed as before.
