### Upgrade notes

- Breaking: a `DB.transaction` whose body returns while a nested `DB.transaction` is still open (a missing `await`, or an error of `Future.wait(..., eagerError: true)` caught while another nested call still runs) now rolls back and throws a `StateError` that names the open savepoint. Before, it committed the nested writes, dropped their `afterCommit` callbacks (queued jobs, cache invalidations) and ran their rollback callbacks. Await every nested call; `dartisan lint` (`unawaited_in_db_transaction`) reports a call that is a statement of its own, in `unawaited(...)` or followed by `.ignore()`, not one kept in a variable (#1023).
- A transaction whose body returns while the unique lock of a job dispatched in it is still being taken now waits for the lock before it commits. If the lock store does not answer within 10 seconds, it rolls back with a `StateError` that names the job. A dispatch that fails and that nothing awaits is logged and does not roll back, as before.

### Fixed

- A unique job is no longer lost when it is pushed again while an un-awaited push of a transaction that rolled back is still taking its lock: by the next attempt of `transaction(attempts:)`, by the parent of a failed savepoint, or after a timeout. The new push waits until that lock is given back. If the lock store does not answer within 10 seconds, the push throws a `TimeoutException`, so a transaction that awaits it rolls back instead of committing without the job; a push that nothing awaits logs its error, as before (#1024).
- A push or an `afterCommit` callback made by late work (a timer, an un-awaited future) of a transaction that rolled back is still dropped, and a debug line now says so, with the name of the job (#1025).
- An eager load with a limit left over from a transaction that has ended no longer fails the same first load of a concurrent caller with its own `StateError` (#1025).
- `Queue.dispatch` of a unique job that nothing awaits, inside a transaction and with the unique locks in the database, no longer loses the job when the body returns before the lock is taken.
- A query or a nested `DB.transaction` waiting for its turn behind a nested one that hangs now fails when the transaction around both ends, for example at its `timeout`. It used to wait as long as the other one hung.
- The background refresh of `Cache.flexible` started inside a transaction now runs outside it. It used to fail once the transaction had ended, and its queries were part of that transaction.
