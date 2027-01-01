### Changed

- `daravel_native` comes with version 0.2.0 of its native core. `dart build cli` and `dart run` fetch that library from GitHub, as they did 0.1.0; a build that cannot says so and goes on with `relic_native`.

### Fixed

- `daravel_native`: whoever waits for what it sent a WebSocket client hears that the client is gone also when it paused reading right after. Before, it heard so only once it read on or sent more.
- `daravel_native`: an answer or a message that the system had no memory for at that moment (`ENOBUFS`) is tried again every quarter of a second. Before, it waited for the next one on that connection, and an answer until the time of `HTTP_SEND_TIMEOUT` was over.
- `daravel_native`: a turn of the event loop accepts 256 new connections at most, also while more of them keep coming, so a crowd holds up the open connections less.
- `daravel_native`: a client that sent a long body, closed its side behind it and read only then gets the whole of an early answer (a `413`, say). Before, it got the beginning and a reset when a part of its body was not read yet as both sides ended.
