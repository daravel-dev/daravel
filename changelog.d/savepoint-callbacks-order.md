### Fixed

- The callbacks of a nested transaction (`afterRollback`; `afterCommit` in a `refreshDatabase` test) end before the next nested transaction of the same level starts, as in 1.29, and so does a transaction they start without waiting for it. Their own queries no longer wait for nested transactions that wait for them.
