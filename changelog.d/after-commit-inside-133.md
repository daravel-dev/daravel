### Fixed

- A unique job pushed to the `database` queue inside a transaction (`beforeCommit()`, `QUEUE_AFTER_COMMIT=false`, or the after-commit work of a transaction on another connection inside it) gives its lock back when that transaction rolls back and takes its row away. With `beforeCommit()` the lock stayed until now, and later dispatches of that id were skipped until `uniqueFor` had passed, a year by default. A debounced job taken away like that no longer counts as the first of its burst.
- What waits for the commit of a transaction (jobs, `DB.afterCommit`) runs outside the transaction around that one, on another connection, when that is over by then because its `timeout:` passed. Until now a query of it on the connection of the outer one failed.
- The log line of a push that failed after the commit names the job.
