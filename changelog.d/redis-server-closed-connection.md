### Fixed

- `daravel_redis`: a connection the server closed (a restart, a failover, a proxy's idle timeout) is closed on this side too. Its socket stayed open after the client had reconnected and kept the process alive after `Application.shutdown()`: a `dartisan` command or a worker that had lived through a reconnect did not exit on `SIGTERM` until its process manager killed it (#622).
