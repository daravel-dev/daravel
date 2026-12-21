### Fixed

- The `database` cache store on MySQL and MariaDB: an owner taking its lock again within the same second got `false`, although it held the lock. The take-over `UPDATE` wrote the values the row already had, and these servers count the rows an `UPDATE` changed, not those it found; a take-over that changes no row now checks whether the lock is the owner's (#881).
