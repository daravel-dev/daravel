### Upgrade notes

- Breaking: a `DB.transaction` whose body returns while a nested `DB.transaction` is still open (a missing `await`, or an error of `Future.wait(..., eagerError: true)` caught while another nested call still runs) now rolls back and throws a `StateError` that names the open savepoint. Before, it committed the nested writes, dropped their `afterCommit` callbacks (queued jobs, cache invalidations) and ran their rollback callbacks. Await every nested call; `dartisan lint` (`unawaited_in_db_transaction`) finds the missing ones (#1023).

### Fixed

- A unique job is no longer lost when it is pushed again while an un-awaited push of a transaction that rolled back is still taking its lock: by the next attempt of `transaction(attempts:)`, by the parent of a failed savepoint, or after a timeout. The new push waits until that lock is given back. If the lock store does not answer within 10 seconds, the push throws a `TimeoutException`, so its transaction rolls back instead of committing without the job (#1024).
