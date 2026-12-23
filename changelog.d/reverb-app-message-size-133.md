### Fixed

- Broadcasting: an application of a provider that cannot list its applications (`REVERB_APPS_PROVIDER=database`, or your own `BroadcastAppProvider`) takes messages up to its own `max_message_size`, also above `REVERB_APP_MAX_MESSAGE_SIZE`; the connection was closed with `1009` at the setting. The provider is asked once for each connection, before the upgrade; when it fails, the connection is refused as before, and the client comes again. `daravel_reverb` no longer warns of a `max_message_size` in `REVERB_APPS` above the setting, which it said would not work.
