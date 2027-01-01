### Fixed

- `Cast.enumeration` refuses a value that is no name of its enum with an `ArgumentError` when it is set, where it was stored and read as null from then on; Laravel throws a `ValueError`

### Upgrade notes

- Setting an attribute with `Cast.enumeration` to anything but null, one of its values or the name of one (a value of another enum counts by its name) throws an `ArgumentError`. Validate it first (`Rules.enumValues`), or use `Cast.string` for a column that holds names the enum does not have. Rows that hold such a text are read as before
