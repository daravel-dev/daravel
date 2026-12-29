### Added

- `daravel_reverb_client`: `Echo.reverb(connectTimeout:)`, how long a connection may take until the server's `pusher:connection_established`: 15 seconds, and twice that after a try that ran out, up to four times, as in pusher-js.

### Upgrade notes

- `daravel_reverb_client`: a connection that is not established within `connectTimeout` goes to `unavailable` and is tried again. On a network or a server that needs longer than 60 seconds for it, give `Echo.reverb` a longer one.
- `daravel_reverb_client`: a client that Laravel Reverb refuses with a code from 4000 to 4099 (an unknown key, a forbidden origin, no connection left) is `disconnected` and stays so until `connect()`; it went on trying before. An application that waits for a place on a full server (4004) calls `connect()` itself.
- `daravel_reverb_client`: `echo.private(…)` (`channel`, `join`, `encryptedPrivate`) for a channel whose subscription failed makes a new authorization request on a connection that is up; it did nothing before. Code that asks for such a channel in its `error` callback only to reach it (to stop a listener) keeps the channel in a variable instead, or it asks the endpoint again and again.
- `daravel_reverb_client`: a token callback that asks the user first (a sign-in screen) has the 30 seconds of `EchoAuth.bearer` now; give it a longer `timeout`, or let it fail and ask for the channel again after the sign-in.

### Fixed

- `daravel_reverb_client`: a connection that opened and then stayed silent, or whose upgrade was never answered, left the client `connecting` for ever, and `connect()` did nothing. It is closed after `connectTimeout`, and the client tries again.
- `daravel_reverb_client`: `await echo.disconnect()` did not end while the upgrade of the WebSocket had no answer. It ends at once then, and an answer that comes later is closed.
- `daravel_reverb_client`: a `pusher:connection_established` whose `socket_id` was missing, empty or no text made the client `connected`, and no channel was ever subscribed. It is an error on `onError` now (`{type: HandshakeError, error}`), and the client tries again after a backoff.
- `daravel_reverb_client`: a `pusher:error` that comes in place of `pusher:connection_established` counts as the answer, as in pusher-js: Laravel Reverb closes such a connection without a code, so a client that was refused for good (4000 to 4099) tried again for ever.
- `daravel_reverb_client`: a channel joined by a listener of `onConnectionStateChange` (or by code that awaited `connected` on it) was authorized and subscribed twice on that connection, and `subscribedTo` was called twice.
- `daravel_reverb_client`: `disconnect()` from a listener of `connected` left the ping timer of that connection running, which reported a lost connection later, or cut the one that a `connect()` had opened meanwhile.
- `daravel_reverb_client`: a channel whose authorization or subscription failed (an expired token) stayed without a subscription until the next connection, also when the application asked for it again. Asking for it again subscribes it, with the listeners it has, as in pusher-js; an `error` listener that adds another one does not throw any more.
- `daravel_reverb_client`: a channel left while its subscription was on its way, and joined again before that ended or after a reconnect, still called the listeners from before: a screen that was closed and opened again quickly got every event twice, once for the screen that is gone.
- `daravel_reverb_client`: a connection on which messages arrived was given up when the pong of a ping was late or never came (a slow line with much to deliver, a server whose rate limit counts the ping). Any message counts as a sign of life now, as in pusher-js.
- `daravel_reverb_client`: a subscription that the rate limit of the server refused (`pusher:error` `4301`, which names no channel) was lost without a word until the next connection. The subscriptions that the server has not confirmed are sent again after a pause, longer each time (`reconnectBase` to `reconnectMax`), with the authorization they have. A connection that is closed for the limit (`4301`, `terminate_on_limit`) again and again is opened again after a longer pause each time, not about every second.
- `daravel_reverb_client`: the `timeout` of `EchoAuth.bearer` includes the wait for the token. A token callback that did not come back (a refresh on a dead line) kept its channels waiting for ever, without an error; now the authorization fails with `timeout`, and a token that comes later sends nothing.
- `daravel_reverb_client`: an authorization that ran out of time while its answer was arriving went on reading it, with all of it in memory, for as long as the endpoint sent. The answer is not read on now, and the connection is closed; one longer than 1 MiB is refused (`longer than 1 MiB`).
- `daravel_reverb_client`: with a server that gives a later connection the socket id of an earlier one (a fake one in a test, say), no private channel was authorized on it (`EchoAuthException`, `closed`), and an authorization of the earlier connection that ended late could subscribe a channel a second time.
