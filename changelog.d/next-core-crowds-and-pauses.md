### Fixed

- `daravel_native`: with the next core library, whoever waits for what it sent a WebSocket client hears that the client is gone also when it paused reading right after. Before, it heard so only once it read on or sent more.
- `daravel_native`: with the next core library, an answer or a message that the system had no memory for at that moment (`ENOBUFS`) is tried again every quarter of a second. Before, it waited for the next one on that connection, and an answer until the time of `HTTP_SEND_TIMEOUT` was over.
- `daravel_native`: with the next core library, a turn of the event loop accepts 256 new connections at most, also while more of them keep coming, so a crowd holds up the open connections less.
- `daravel_native`: with the next core library, a client that sent a long body, closed its side behind it and read only then gets the whole of an early answer (a `413`, say). Before, it got the beginning and a reset when a part of its body was not read yet as both sides ended.
