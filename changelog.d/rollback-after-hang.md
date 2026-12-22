### Fixed

- An after-commit callback that uses the database (a role change with `CACHE_STORE=database`, a job pushed after the commit to the `database` queue) no longer waits for itself without end in a `refreshDatabase` test, and one that throws there no longer makes the test's later queries fail. In an application the same held for an `afterRollback` callback of a nested transaction that rolls back, such as the release of the lock of a unique job dispatched after the commit, with `CACHE_STORE=database`.
- A transaction that such a callback starts runs before the next nested transaction of the same level, also when the callback does not wait for it; it ran after the ones already waiting. A callback's own queries do not wait for those either: they could wait for each other without end.
