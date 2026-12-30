### Upgrade notes

- Broadcasting over several servers with the `database` driver: a client that connects while the tables of `CreateBroadcastingTables` are missing, or the database is away, is refused with `4100` at once. It was let in before, and closed with its first subscription.

### Fixed

- Broadcasting over several servers with the `database` driver: a server whose relay could not read the database as its first client came gave its clients every message of the last minutes as a new one, once the database was back. The relay does not start then: the client is refused with `4100`, comes back after a pause, and the next one starts it.
- Presence channels over several servers with the `database` driver: a member whose connection ended while the database was away for a moment stayed on the list for as long as its server ran, and took a place under `REVERB_APP_MAX_PRESENCE_MEMBERS`. It is removed with the next heartbeat (10 seconds), and the others get `member_removed`.
- Presence channels over several servers with the `database` driver: a client that joined just as another one subscribed again to the same channel could get a list of members without that one, and was not told of it afterwards.
