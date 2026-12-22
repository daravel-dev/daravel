### Upgrade notes

- Breaking: a `DB.transaction` whose body returns while a nested `DB.transaction` is still open (a missing `await`, or an error of `Future.wait(..., eagerError: true)` caught while another nested call still runs) now rolls back and throws a `StateError` that names the open savepoint. Before, it committed the nested writes, dropped their `afterCommit` callbacks (queued jobs, cache invalidations) and ran their rollback callbacks. Await every nested call; `dartisan lint` (`unawaited_in_db_transaction`) finds the missing ones (#1023).
