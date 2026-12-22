### Fixed

- A transaction that a callback of a nested transaction starts (`afterRollback`; `afterCommit` in a `refreshDatabase` test) runs before the next nested transaction of the same level, also when the callback does not wait for it; it ran after the ones already waiting. A callback's own queries do not wait for those either: they could wait for each other without end.
