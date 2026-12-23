### Added

- `CursorOrderError`, the `StateError` that `cursorPaginate()` throws when it cannot follow the order of the query, with the `order` at fault. Catch it where a client chooses the order.

### Fixed

- `daravel_teorion`: a list with `pagination=cursor` answers `400`, naming the parameter (`CursorPaginationException`), when a cursor cannot follow the order: with `order_null_bottoms[]`, or a sort by an expression of `customSorts` or `sortScope`, a joined column that is not selected, a count such as `comments_count` outside SQLite, or a column of bytes. It was a `500`. When your own `defaultSort` or scope is such an order, `pagination` is refused. A list without any sort goes by the model's key.
- MySQL: a `?cursor=` with a value that the column cannot be compared with (error 3988) gives the first page, like other values that the database refuses. It was a `500`.

### Upgrade notes

- `CursorOrderError` (`package:daravel/daravel.dart`, `package:daravel/database.dart`) and `CursorPaginationException` (`package:daravel_teorion/daravel_teorion.dart`) are new names: an application with a class of that name hides one of the two in the import.
