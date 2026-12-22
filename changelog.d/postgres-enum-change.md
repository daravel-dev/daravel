### Upgrade notes

- Breaking: PostgreSQL: `change()` on an `enumeration` column replaces its `CHECK`, or drops it for another type. A migration that repairs the constraint itself after the change can fail on a new database: `DROP CONSTRAINT <table>_<column>_check` finds nothing after a change to `string`, and `ADD CONSTRAINT` under that name finds it taken after a change of the list. Write `DROP CONSTRAINT IF EXISTS` before either, or remove the repair. A list that leaves out a value some row has now fails with `23514`. A list of the application's own on a `string` column, added without a name (`ADD CHECK (kind IN ('x', 'y'))`), cannot be told from that of an `enumeration`, and a `change()` of the column drops it. `migrate` prints each list that goes with none in its place, and the statement that puts it back; or give it a name with `ADD CONSTRAINT`. A database that an earlier version migrated keeps its old list: compare `pg_constraint` with your migrations.

### Fixed

- PostgreSQL: `enumeration(...).change()` puts the new list of values into force, and `change()` to another type drops the list. The old `CHECK` stayed, so that `migrate` succeeded and the first write of a new value was refused (`23514`). A constraint that the application named itself, or that is more than a list of values of this column, stays.
