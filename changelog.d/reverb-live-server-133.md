### Fixed

- Presence channels with `REVERB_SCALING_ENABLED` and the database: a server that was silent for a minute (a stalled process, a database it could not reach) and lives after all no longer loses its members for good. Another server deleted them and told every client that they left; their connections stayed open, and nobody put them back until they subscribed again. The server now notices with its next heartbeat, within ten seconds, writes its members down again, and the clients get `member_added`. One whose heartbeat arrives just as another server takes it for dead keeps its members.
- Presence channels with `REVERB_SCALING_ENABLED`, the database or Redis: a user with a connection on a server that was silent for 30 seconds, and another one that left elsewhere meanwhile, was announced as gone and never as back. Once that server is back it tells of all its members, within twenty seconds; a client that shows them does not hear of it.
- A worker isolate that crashed and started again keeps its new members when another server is just deleting those of its earlier life. They went with the old ones, because both had one name.
- The members of a server that died with a subscription on its way are deleted, and the clients told, also when the server itself had been forgotten by then. They stayed in `broadcast_members` for good.
- Presence channels with `REVERB_SCALING_ENABLED`, the database or Redis: the clients are told that a member left also when its connection was no longer in the shared state as it did, because the answer to a first try was lost or because its server had been taken for dead. They showed the member until they subscribed again.

### Upgrade notes

- `broadcast_servers.server` and `broadcast_members.server` now hold `<server>/<worker>#<life>`, a new name each time a worker isolate starts, where they held `<server>/<worker>`. No migration is needed, and servers of 1.32 and 1.33 share the tables while you deploy. A query of your own that compares the whole name has to compare what is in front of the `#`.
