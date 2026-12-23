### Fixed

- `REVERB_SCALING_ENABLED` with the database: an event whose transaction commits after more than 64 later events (`Broadcast.send(..., afterCommit: false)` in a transaction that takes its time, or many servers writing at once) reaches the clients of the other servers. They never read it. An event may now commit up to a minute after later ones. A server also no longer reads the last 64 events again each time it looks for new ones.
