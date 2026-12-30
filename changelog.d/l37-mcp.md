### Upgrade notes

- With `MCP_SESSION_STORE=database` a request that changes its session (`logging/setLevel`, `notifications/initialized`) takes a lock, in the table `cache_locks` of the cache migration.

### Fixed

- A client of a stateful MCP endpoint that was in use for longer than `MCP_SESSION_TTL` lost its `GET` stream, and the count of its messages began again: a client that reconnected with its `Last-Event-ID` was sent nothing until the new count had passed that number. A request renews the stream and the count together with the session now, and a `Last-Event-ID` above the count (the cache was emptied) gets the messages that were counted since.
- A `GET` stream of an MCP session lost messages when more than `MCP_STREAM_REPLAY` were queued between two looks (`MCP_STREAM_POLL`), and with `MCP_STREAM_REPLAY=0` it sent none at all. The setting is now only what it says: how many messages a client that reconnects is sent again.
- When a newer `GET` stream of an MCP session took over, the older one went on sending for up to five looks (`MCP_STREAM_POLL`): messages of that time came on both. The older one now sends what was queued before the newer began, and ends.
- Two requests of one `id` in a batch to a stateful MCP endpoint left a timer behind that read the session store every `MCP_STREAM_POLL` for as long as the server ran.
- Two requests of one MCP session at the same time undid what the other had changed: the log level of a `logging/setLevel` was the old one again when `notifications/initialized` was answered after it, and a session that the client had ended with `DELETE` was there again for another `MCP_SESSION_TTL`. A request now writes only what it has changed, under a lock of the session store, and nothing to a session that has ended.
- An MCP response that is a stream sent its answers before the change of the session was saved, so a client that asked again at once could meet the old log level. It is saved first, as with an answer in JSON.
- A cancellation of an MCP request that runs in another isolate stayed in the session store for ten minutes, and cancelled a later request of the same `id` too. It is taken out when it is followed. One that the store does not take is logged, where nothing was said, and the `id` is part of its key as a hash: a long one was more than the key column of a database holds.
- Over stdio (`dartisan mcp:app`) a cancellation waited behind the calls it was to stop once 16 of them ran (`maxConcurrency`), and one for a call that still waited was lost: the call ran all the same. It is followed at once now. Up to `MCP_MAX_BODY` of waiting messages are read ahead for it.
