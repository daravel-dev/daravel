### Fixed

- `daravel_redis`: a lock whose `SET NX` got no reply before the command timeout (a Redis or Valkey server that hangs, as a stopped process does) is no longer left taken (#564). The command had been sent, so the server ran it when it went on, for a caller that had been told `RedisConnectionException`: nobody held the lock, and nobody else got it until its TTL. `RedisStore.acquireLock` now sends a release for its owner behind the `SET` on the same connection before the connection is given up, so the server runs the release after the `SET`. The release cannot see what the `SET` answered and goes by what it would have left: it removes the lock when it is held for that owner and its time to live lies between the TTL asked for and that TTL less the time the `SET` waited (and 50 ms); a lock of someone else stays, and so does one the owner has held for longer than that or took with another TTL. This also covers an acquire that was waiting when the timeout of another command closed the shared connection (it fails with `Connection closed.`). The caller gets the same exception as before.

### Added

- `daravel_redis`: `RedisClient.command` and `RedisConnection.send` take `undo:`, a function (`RedisUndo`) that is given how long the command has waited and returns a command the server is to run after the one sent, behind the commands written before the close, when a timeout or `close()` closes the connection before its reply has come. It is not sent for a command that was not written yet, nor when the connection ended another way (the server closed it, the socket failed, a reply could not be read), and a blocking command, a command a cluster splits over several nodes and one a cluster node answers with `ASK` take none. `RedisConnection.undoCloseTimeout` (1 s) is how long such a close waits for the server to close its side.

### Changed

- `daravel_redis`: closing a connection on which a command sent with `undo:` still waits for its reply (only `RedisStore.acquireLock` sends one) ends the writing side first and reads what the server still sends until the server closes its side, for at most one second, where it destroyed the socket at once; a connection without such a command is closed as before.

### Upgrade notes

- New public name in `package:daravel_redis`: `RedisUndo`. An application that declares this name itself and imports `package:daravel_redis/daravel_redis.dart` without a prefix must hide it or rename its own.
