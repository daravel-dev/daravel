### Fixed

- The callbacks of a nested transaction (`afterRollback`; `afterCommit` in a `refreshDatabase` test) end before the next nested transaction of the same level starts, and their queries no longer wait for it: two started together with `Future.wait` could wait for each other without end.
