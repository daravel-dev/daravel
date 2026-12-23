### Fixed

- PostgreSQL: the statement that `migrate` prints for a list of values dropped by `change()` gives the constraint a name that is free. Two lists of one column got the same name, and so did columns whose names are the same up to 63 bytes, so that the second statement failed with "already exists".
- PostgreSQL: a second list of values that was added to an `enumeration` column without a name goes with the first when `enumeration(...).change()` replaces it, and `migrate` now says so, with the statement that puts it back. It was dropped in silence.
- PostgreSQL: `enumeration(...).change()` of a column that the same change renames twice (`a` to `b`, `b` to `c`) replaces the old list of values. It stayed beside the new one, and refused the new values.
- PostgreSQL: when one change renames a column and drops its list of values, the line that `migrate` prints gives the old names of the constraint and the column. It gave a name in between.
