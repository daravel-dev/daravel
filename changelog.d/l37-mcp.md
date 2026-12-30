### Added

- `Mcp.notify` takes a `sessionTtl`, for an endpoint that `router.mcp` was given one for: the message is kept for that time from its publication on, where it was `MCP_SESSION_TTL`. A request renews the session and the count of its messages, not the messages.

### Upgrade notes

- With `MCP_SESSION_STORE=database` a request that changes its session (`logging/setLevel`, `notifications/initialized`) takes a lock, in the table `cache_locks` of the cache migration.
- Breaking: `{name}` in the URI template of an MCP resource matches no value with a `/` or `\` in it when they are percent-encoded either (`%2F`, `%5C`), as the guide says. A template whose values hold a `/` takes `{+name}`.

### Fixed

- A client of a stateful MCP endpoint that was in use for longer than `MCP_SESSION_TTL` lost its `GET` stream, and the count of its messages began again: a client that reconnected with its `Last-Event-ID` was sent nothing until the new count had passed that number. A request renews the stream and the count together with the session now, and a `Last-Event-ID` above the count (the cache was emptied) gets the messages that were counted since.
- A `GET` stream of an MCP session lost messages when more than `MCP_STREAM_REPLAY` were queued between two looks (`MCP_STREAM_POLL`), and with `MCP_STREAM_REPLAY=0` it sent none at all. The setting is now only what it says: how many messages a client that reconnects is sent again.
- When a newer `GET` stream of an MCP session took over, the older one went on sending for up to five looks (`MCP_STREAM_POLL`): messages of that time came on both. The older one now sends what was queued before the newer began, and ends.
- Two requests of one `id` in a batch to a stateful MCP endpoint left a timer behind that read the session store every `MCP_STREAM_POLL` for as long as the server ran.
- Two requests of one MCP session at the same time undid what the other had changed: the log level of a `logging/setLevel` was the old one again when `notifications/initialized` was answered after it, and a session that the client had ended with `DELETE` was there again for another `MCP_SESSION_TTL`. A request now writes only what it has changed, under a lock of the session store, and nothing to a session that has ended.
- An MCP response that is a stream sent its answers before the change of the session was saved, so a client that asked again at once could meet the old log level. It is saved first, as with an answer in JSON, and a `logging/setLevel` that could not be saved is an error with the code `-32603`; the calls beside it in the batch keep their answers.
- A cancellation of an MCP request that runs in another isolate stayed in the session store for ten minutes, and cancelled a later request of the same `id` too. It is taken out when it is followed. One that the store does not take is logged, where nothing was said, and the `id` is part of its key as a hash: a long one was more than the key column of a database holds.
- Over stdio (`dartisan mcp:app`) a cancellation waited behind the calls it was to stop once 16 of them ran (`maxConcurrency`), and one for a call that still waited was lost: the call ran all the same. It is followed at once now, in a batch too. Up to `MCP_MAX_BODY` of waiting messages are read ahead for it.
- Over stdio (`dartisan mcp:app`) a client waited for ever for the answer of a tool that returned a `DateTime`, an enum or a `BigInt` in a map, and an error that nobody caught could end the process; so it was when `--user` could not be looked up (the database was down). Answers are written as over HTTP now, and one that has no JSON (a `NaN`), or whose user cannot be looked up, is an error with the code `-32603`; the cause is in the log.
- An MCP response that is a stream ended without an answer when the result, or a log or progress message, had no JSON (a `NaN`): the client went on waiting. Such an answer is an error with the code `-32603`, and such a message is an error of the handler that sends it; the cause is in the log.
- `Mcp.notify` for a session whose client reads no messages kept every one of them for `MCP_SESSION_TTL`: a few busy sessions pushed others out of the `process` cache store (`CACHE_PROCESS_MAX_ENTRIES`, 10000), whose clients then got a 404. The last 1000 of a session are kept, or `MCP_STREAM_REPLAY` when that is more.
- `resources/read` of a URI whose percent-encoding is no UTF-8 (`%FF`) was an internal error, logged as one, when a resource template came that far. It is `-32002` (resource not found), as for any URI that nothing matches.
