### Added

- `daravel_reverb_client`: `Echo.reverb(connectTimeout:)`, how long a connection may take until the server's `pusher:connection_established`: 15 seconds, and twice that after a try that ran out, up to four times, as in pusher-js.

### Upgrade notes

- `daravel_reverb_client`: a connection that is not established within `connectTimeout` goes to `unavailable` and is tried again. On a network or a server that needs longer than 60 seconds for it, give `Echo.reverb` a longer one.

### Fixed

- `daravel_reverb_client`: a connection that opened and then stayed silent, or whose upgrade was never answered, left the client `connecting` for ever, and `connect()` did nothing. It is closed after `connectTimeout`, and the client tries again.
- `daravel_reverb_client`: `await echo.disconnect()` did not end while the upgrade of the WebSocket had no answer. It ends at once then, and an answer that comes later is closed.
- `daravel_reverb_client`: a `pusher:connection_established` whose `socket_id` was missing, empty or no text made the client `connected`, and no channel was ever subscribed. It is an error on `onError` now (`{type: HandshakeError, error}`), and the client tries again after a backoff.
