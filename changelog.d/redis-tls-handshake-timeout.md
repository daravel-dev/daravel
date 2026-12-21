### Added

- `daravel_redis`: `RedisConnection.open()` takes `cancel`: when that future completes while the socket is still opening, the TCP connect or the TLS handshake ends at once (once the address is resolved) and `open()` fails with `RedisConnectionException('Connection closed.')`. (#854)

### Fixed

- `daravel_redis`: a `rediss://` server, or a proxy in front of one, that accepted the TCP connection and never finished the TLS handshake kept the connect waiting for ever: the connect timeout bounded only the TCP connect, the client's `close()` could not end it, and the process did not exit after `Application.shutdown()`. `REDIS_CONNECT_TIMEOUT` now bounds the TCP connect and the TLS handshake together (`Cannot connect to …: the TLS handshake did not finish within 2000ms.`), and `close()` ends a TCP connect or a TLS handshake still under way at once (once the address is resolved: a DNS lookup in progress cannot be interrupted and is waited for), failing the commands waiting for it with `RedisConnectionException('Client closed.')`. A TLS connection is now read and written over the raw socket, since `dart:io` gives no way to end a `SecureSocket` handshake (reported as dart-lang/sdk#65312). A plain TCP connect that times out now fails with `the TCP connect did not finish within …ms.` instead of the operating system's `Connection timed out`. (#854)
