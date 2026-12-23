### Fixed

- `daravel_reverb_client`: an encrypted channel no longer goes deaf after a reconnect. When the authorization of the lost connection answered after the one of the new connection, and the key had changed in between, the old key replaced the new one, and every event was dropped with a `DecryptionError` until the next reconnect.
- `daravel_reverb_client`: `connect()` right after `disconnect()`, without waiting for its future, opens a new connection. It did nothing while the old WebSocket was closing, and the client ended `disconnected`; while the client was reconnecting, it opened a connection that the running `disconnect()` then reported as `disconnected` and left open.

### Upgrade notes

- `daravel_reverb_client`: `Echo.connectionState` is `disconnected` as soon as `disconnect()` is called, and `onConnectionStateChange` says so then; both waited for the WebSocket to close. The future of `disconnect()` still ends when it is closed.
