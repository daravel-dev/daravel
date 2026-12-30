### Upgrade notes

- Broadcasting over several servers with the `database` driver: a client that connects while the tables of `CreateBroadcastingTables` are missing, or the database is away, is refused with `4100` at once. It was let in before, and closed with its first subscription.

### Fixed

- Broadcasting over several servers with the `database` driver: a server whose relay could not read the database as its first client came gave its clients every message of the last minutes as a new one, once the database was back. The relay does not start then: the client is refused with `4100`, comes back after a pause, and the next one starts it.
