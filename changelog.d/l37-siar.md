### Upgrade notes

- Broadcasting over several servers with the `database` driver: a client that connects while the tables of `CreateBroadcastingTables` are missing, or the database is away, is refused with `4100` at once. It was let in before, and closed with its first subscription.
- Broadcasting: `POST /apps/{id}/events` with an empty `channels`, or with something in it that is no text, is a 422. It was a 200 that published nothing, or to a channel named `null` or `42`.

### Fixed

- Broadcasting over several servers with the `database` driver: a server whose relay could not read the database as its first client came gave its clients every message of the last minutes as a new one, once the database was back. The relay does not start then: the client is refused with `4100`, comes back after a pause, and the next one starts it.
- Presence channels over several servers, with the `database` driver and with Redis: a member whose connection ended while that was away for a moment stayed on the list for as long as its server ran, and took a place under `REVERB_APP_MAX_PRESENCE_MEMBERS`. It is removed with the next heartbeat (10 seconds), and the others get `member_removed`.
- Presence channels over several servers with the `database` driver: a client that joined just as another one subscribed again to the same channel could get a list of members without that one, and was not told of it afterwards.
- Broadcasting over several servers: while the start of the relay hung, each new connection waited without an answer and without an end. It is refused with `4100` after 30 seconds, counted from when the start began, and served as soon as the relay has started.
- Broadcasting: when the relay or the shared state did not answer to a client event or an unsubscribe, whatever the client sent after it (a `pusher:ping` too) had no answer, on a connection that stayed open. The connection is closed with `4100` after 30 seconds then, as for a subscription, and the client comes back.
- Presence channels over several servers with the `database` driver on PostgreSQL, MySQL and MariaDB: a user whose server had crashed, and who joined on another one just as their old connections were deleted, could be missing from the lists of the others from then on. They get `member_added`.
- Broadcasting: when the shared state did not answer as a connection that had ended left one of its channels, it never left the others, whose members stayed.
- Broadcasting: `BroadcastShed` named every channel of a broadcast to several when only some of them were dropped. It names those that were.
- Broadcasting: `POST /apps/{id}/events` published to channels named `null` and `42` when `channels` had such values in it.
- `SseStateChannel.close()` lost a throttled change whose period had ended when the isolate was too busy for its timer to have run; the subscribers get it before the end.
- WebSockets: `await socket.addStream(stream)` did not end when the client went away or the socket was closed while the stream was silent, and the stream stayed listened to. It ends with the socket, and the stream is cancelled.
- WebSockets: empty frames for a client that does not read were queued without a limit; each counts for one byte of `maxBufferedBytes`.
- Broadcasting over several servers with the `database` driver: with many ids in `broadcast_messages` that never came (`auto_increment_increment`, transactions that were rolled back), a message whose transaction ended later than those of 500 others was never delivered to the other servers. The last 5,000 gaps are looked for, for up to a minute.
- `Response.sse`: with an `async*` source that was waiting for something (`await for` over a quiet stream, a long pause), the stream did not end when the server drained: the client was not told to reconnect, and the stop waited for it until it was forced. It ends at once.
- Cache channels over several servers with the `database` driver: a client that subscribed just after another server had sent events got the last one first, then the older ones, then the last one again, and showed an old state for up to a second. It gets them in their order, each once. Only one that is being sent at the very moment it subscribes, or that the database takes over a second to bring, may still come first and once more in its place.
