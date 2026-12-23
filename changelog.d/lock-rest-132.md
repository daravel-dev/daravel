### Changed

- `migrate` prints `Skipped:` and the name of a migration that another process did while this one waited. In code, `Migrator.locked` takes `onSkipped:`.
- The message for a migration lock whose second connection did not come in time no longer takes a pooler for granted: a server that is slow to answer gives the same error, on MySQL too.

### Fixed

- `migrate` whose lock was lost in the middle of a migration (its connection broke) could run that migration beside another release that took the lock meanwhile: changes to data were made twice, and both releases reported success. On PostgreSQL and MySQL the other release now waits until the migration has ended, for `DB_MIGRATION_LOCK_TIMEOUT` seconds at most, and leaves it out. A migration whose `withinTransaction` is false is not covered.
- `migrate` behind a pooler in session mode that has no connection for the lock gives up with `DB_CONNECT_TIMEOUT=0` too, ten seconds after `DB_MIGRATION_LOCK_TIMEOUT`.
- `Cache.flexible`: a background refresh that never ends kept its isolate from refreshing that key until the restart. It does so for 15 minutes now, as it did elsewhere.
- `Cache.flexible`: an isolate that read the stale value just before another one had refreshed it no longer computes it again.
- `Cache.remember` and `Cache.flexible` with `lockTimeout: Duration.zero`: callers of the same isolate no longer join a computation that has run for five minutes.

### Upgrade notes

- Breaking: `migrate` looks at the `migrations` table again before each migration that runs in a transaction. One that an earlier migration of the same run recorded there by itself is left out now; before, it ran all the same, as in Laravel.
- Breaking: PostgreSQL: a migration that begins with `SET TRANSACTION` (an isolation level, a snapshot) fails with "must be called before any query", because `migrate` asks for its lock first in the same transaction. Give it `bool get withinTransaction => false` and open the transaction in it, or set `default_transaction_isolation` for the user that migrates.
