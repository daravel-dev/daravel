### Fixed

- `unique:users,email,[id]` skips no row when the `id` in the request is a list or an object, as the guide says. The text of it was compared with the key column, which PostgreSQL refuses for a number or a UUID: a 500 any client could cause.
