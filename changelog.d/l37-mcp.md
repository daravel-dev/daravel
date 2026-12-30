### Fixed

- A client of a stateful MCP endpoint that was in use for longer than `MCP_SESSION_TTL` lost its `GET` stream, and the count of its messages began again: a client that reconnected with its `Last-Event-ID` was sent nothing until the new count had passed that number. A request renews the stream and the count together with the session now, and a `Last-Event-ID` above the count (the cache was emptied) gets the messages that were counted since.
