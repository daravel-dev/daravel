### Fixed

- A queue worker whose cache store of `queue:restart` and `queue:pause` takes a call and never answers waits ten seconds for it, and goes on; it took no further job and did not stop when told to. A queue that it knew as paused stays paused while the store cannot be read, where a store that failed set its jobs going.
