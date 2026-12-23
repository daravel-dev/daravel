### Fixed

- SQLite: `change()` keeps the `CHECK`s of a column that the application wrote. It took any that says the column is one of a list, such as `CONSTRAINT valid_status CHECK (status IN (0, 1))`, for the list of an `enumeration` and dropped it. Only the list that Daravel or Laravel wrote is replaced now, and when it goes with none in its place, `migrate` prints it.
