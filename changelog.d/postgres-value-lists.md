### Fixed

- PostgreSQL: the statement that `migrate` prints for a list of values dropped by `change()` gives the constraint a name that is free. Two lists of one column got the same name, and so did columns whose names are the same up to 63 bytes, so that the second statement failed with "already exists".
