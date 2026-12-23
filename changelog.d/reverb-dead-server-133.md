### Fixed

- Presence channels with `REVERB_SCALING_ENABLED`: when a server or a worker isolate dies, the clients of every server get `member_removed` for its members who have no connection elsewhere, within two minutes (as soon as it starts again under the same name). The list of members was right after 30 seconds, but a client that was on the channel already showed them until it subscribed again. This holds for the database and for Redis, where the members of a dead server also stayed in Redis on a channel that nobody joined or left.
- After an outage of the database or of Redis, the first server to be back no longer deletes the members of the servers that have not sent a heartbeat yet: it waits until it has sent its own for 30 seconds.
