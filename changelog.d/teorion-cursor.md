### Added

- `CursorOrderError`, the `StateError` that `cursorPaginate()` throws when it cannot follow the order of the query, with the `order` at fault. Catch it where a client chooses the order.

### Fixed

- daravel_teorion: a client could cause a `500` by adding `pagination=cursor` to a list. With `order_null_bottoms[]`, or a sort that a cursor cannot follow (an expression of `customSorts` or `sortScope`, a joined column that is not selected, a count such as `comments_count` outside SQLite, a column of bytes), the answer is now a `400` that names the parameter (`CursorPaginationException`). When your own `defaultSort` or scope is such an order, `pagination` is refused. A list without any sort goes by the model's key.
- MySQL: a `?cursor=` with a text such as an emoji for a number column was a `500` (error 3988). It is read as no cursor now, the first page, like other values that the database refuses.

### Upgrade notes

- `CursorOrderError` (`package:daravel/daravel.dart`, `package:daravel/database.dart`) and `CursorPaginationException` (`package:daravel_teorion/daravel_teorion.dart`) are new names: an application with a class of that name hides one of the two in the import.
