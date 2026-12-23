### Added

- PostgreSQL: `DB_PGSQL_SHARED_READS` (`shared_reads` in a connection's options, `PostgresDriver(sharedReads:)`) lets up to that many short reads use one connection at once when the whole pool is taken. Off by default; `8` suits an application with many short reads at a time. Only a plain `SELECT` outside a transaction that has been short before shares, and a lost connection then fails all the reads on it. The guide says when it gives nothing ([Database](https://github.com/daravel-dev/daravel/blob/main/docs/guide/database.md#short-reads-that-share-a-connection)).
