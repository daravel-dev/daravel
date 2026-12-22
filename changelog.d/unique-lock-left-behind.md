### Changed

- A dispatch of a unique job that is skipped because its lock is held is logged at `notice` level, once per id and hour in each isolate, and otherwise at `debug` as before.

### Fixed

- A unique job whose worker was killed, or whose lock store was down, just as the job ended no longer leaves its lock behind. In 1.30 and earlier every later dispatch of that id was then skipped until `uniqueFor` ended, a year when it is not set; a lock left behind before the upgrade stays until then, unless you release it. The lock and the job are now given up in one transaction when both are in one database, and otherwise the lock goes first, as in Laravel, so such a job can run again instead. A store that is down, or does not answer within five seconds, gives one warning, and the process tries again for an hour as long as it takes jobs.
- A unique job that ran for longer than its `uniqueFor` no longer releases the lock of a later dispatch of the same id when it ends, as it did in 1.30 and earlier.
