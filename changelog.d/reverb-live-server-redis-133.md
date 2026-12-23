### Fixed

- Presence channels with `REVERB_SCALING_DRIVER=redis`: a server that was silent for 30 seconds and lives after all no longer loses its members for good, as with the database. It notices with its next heartbeat, puts its members back, and the clients get `member_added`. The same brings the members back after Redis lost its data (a restart without persistence, a `FLUSHDB`; on a Redis Cluster not when only one node lost it, unless that node had the heartbeat): until now they were gone until each client subscribed again.
- The clients are told of the members of a dead server also when the server that deletes them dies in between: Redis deletes and publishes in one step.
- The members of a dead server no longer stay in Redis for good in two rare cases: it had come back for a moment while another server went through the channels, or somebody joined a channel just as the last member left it, and the server of that member crashed later.

### Upgrade notes

- The heartbeat keys (`daravel:broadcast:server:*`) and the entries of the channels now name `<server>/<worker>#<life>`, a new name each time a worker isolate starts. Servers of 1.32 and 1.33 share the keys while you deploy.
