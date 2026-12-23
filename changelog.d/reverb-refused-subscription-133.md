### Fixed

- WebSocket server: a subscription it refuses (too many channels, a full presence channel, a presence member that is too large, a wrong signature, a name that is not valid) is told to its channel with `pusher:subscription_error` and `{type, error, status}`, after the `pusher:error` as before, so the channel's `.error()` in Laravel Echo and in `daravel_reverb_client` is called. In `daravel_reverb_client` such a channel waited for ever, and leaving and joining it again on the same connection did not subscribe it.

### Upgrade notes

- A client that is refused a subscription now gets two frames, `pusher:error` and `pusher:subscription_error`. Upgrading can change what an application sees: an `.error()` listener that was silent is called.
