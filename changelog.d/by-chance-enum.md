### Upgrade notes

- Breaking: setting an attribute with `Cast.enumeration` to a value that its enum does not have, an empty text too, throws an `ArgumentError`, a `500` in a request; Laravel throws a `ValueError`. Such a value was stored, and read as null from then on. Validate it first (`Rules.enumValues`), or use `Cast.string` for a column that holds names the enum does not have. Null, a value of the enum and its name are taken as before, and rows that hold another text are still read, as null.
