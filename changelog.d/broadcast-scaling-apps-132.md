### Fixed

- `REVERB_SCALING_ENABLED=true` shares frames, presence members and cache channels between servers also when every application comes from `REVERB_APPS`, the `reverb_apps` table or `withBroadcasting(apps:)`, without `REVERB_APP_*`. Each server kept them to itself, without a word.
- A client whose subscribe or leave meets a scaling store that is down is closed with `4100` (reconnect after a backoff), as the guide says; with a database or Redis error it was `4200` (reconnect at once).
- An unsubscribe whose leave fails in the shared state is tried again when the connection closes, so no presence member stays behind.

### Upgrade notes

- Breaking: with `REVERB_SCALING_ENABLED=true` and applications from `REVERB_APPS`, `reverb_apps` or `withBroadcasting(apps:)` alone, the server now needs what scaling needs: the tables of `CreateBroadcastingTables` (run `dartisan migrate`), or the driver `REVERB_SCALING_DRIVER` names. Without the tables `Broadcast.send` throws, and a client is closed with `4100` when it subscribes.
