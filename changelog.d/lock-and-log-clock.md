### Changed

- A lock on the `process` and `memory` stores ends by the time that has passed and no longer by the time of day: setting the system's clock forward does not hand a held lock to a second owner, nor a lock on the `file` store to another isolate of the same server, and setting it back does not keep a lock for longer. The guide says what a clock that is set does to a lock file and to a row of `cache_locks`, and that both tables of the `database` store keep whole seconds.

### Fixed

- The daily log file is tried again 5 seconds after it could not be written also when the system's clock is set back meanwhile. The pause was measured by the time of day, so the log stayed off until the clock had caught up.
