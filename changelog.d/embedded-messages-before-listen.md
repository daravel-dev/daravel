### Fixed

- A message `EmbeddedWorkers.send` sends to a custom embedded worker before its entry listens to `EmbeddedControl.messages` is kept for its first listener, in order, instead of being dropped (the last 256 at most: past them the oldest is dropped and a warning logged once, so a worker that never listens keeps no more): a `pause` sent to the embedded `horizon` worker while its master was still starting was lost, and its supervisors went on taking jobs.
