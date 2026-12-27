### Added

- `increment()` and `decrement()` of a model query take the other columns to write as their third argument, `Post.query().where('id', id).increment('views', 1, {'seen': true})`, as those of a model and of `DB.table()` do.

### Changed

- `increment()` and `decrement()` of a model query write `updated_at` too, as Laravel's do and as its `update()` does. A model with `timestamps: false`, and a table without the column, are written as before. Give the model of such a table `timestamps: false`: its columns are asked for before each of these writes otherwise. `DB.table(...).increment()` writes only what it is given.

### Upgrade notes

- `Post.query().increment('views')` moves `updated_at` of the rows it writes, so a list ordered by it, a cache key or an ETag made of it changes with every count. To leave it alone write through `DB.table('posts')`, which knows none of the scopes of the model: give their conditions yourself. A `bulkWriteGuards` guard sees `updated_at` among the `values` of an `increment` and a `decrement` now, as of an `update`.
