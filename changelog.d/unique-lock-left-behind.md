### Changed

- A dispatch of a unique job that is skipped because its lock is held is logged at `notice` level, once per id and hour in each isolate, and otherwise at `debug` as before.

### Fixed

- A unique job whose worker was killed, or whose lock store was down, just as the job ended no longer leaves its lock behind, which skipped every later dispatch of that id until `uniqueFor` ended, a year when it is not set. The lock and the job are now given up in one transaction when both are in one database, and otherwise the lock goes first, as in Laravel, so such a job can run again instead. A store that is down gives one warning, and the worker tries again for an hour.
- A unique job that ran for longer than its `uniqueFor` no longer releases the lock of a later dispatch of the same id when it ends.
