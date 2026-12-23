### Fixed

- `daravel_reverb_client`: an encrypted channel no longer goes deaf after a reconnect. When the authorization of the lost connection answered after the one of the new connection, and the key had changed in between, the old key replaced the new one, and every event was dropped with a `DecryptionError` until the next reconnect.
