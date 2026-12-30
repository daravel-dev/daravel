### Upgrade notes

- `save()` of a model whose primary key was changed throws a `ModelNotFoundException` when its row is not there any more, and the model keeps the key it had. It returned `true` and took the new key. A `save()` that leaves the key alone still returns `true` for a row that is gone, as in Laravel.
- `restore()` of a query, and `update()`, `delete()`, `forceDelete()`, `increment()` and `decrement()` after `onlyTrashed()`, throw a `StateError` on a model without `softDeletes`, before anything is sent. They wrote every row the query matched.
- `restore()` of a model that has no row, new or deleted for good, returns `false` and writes nothing; `restoring` and `restored` do not fire. It inserted the model. Call `save()` to insert it.

### Fixed

- A model whose row somebody else had deleted, and whose primary key was changed and saved, took the new key for its own although no row was written: a `delete()`, `increment()` or `save()` after that reached another row, the one that has this key. The save is refused now. It asks the database nothing more: it looks at the number of rows its update wrote.
- `Model.query().restore()` on a model without soft deletes emptied the `deleted_at` column of every row the query matched, when the table has a column of that name, and `onlyTrashed().forceDelete()` deleted them all: without soft deletes nothing limits such a write to deleted rows. Both are refused now, as Laravel refuses them for a model without the trait.
- `restore()` on a model after its `forceDelete()` inserted it again, with its old key and the values the instance still held. A model deleted for good stays deleted.
- Two `withoutEvents()` (or `saveQuietly()`, `updateQuietly()`, `deleteQuietly()`) on one model that ran at once and did not end in the reverse order left its events off: no observer heard of that instance any more. The first to end also turned them on while the other still ran. They are off now until the last of them is done.
- With `withRelationshipAutoloading()` or `Model.automaticallyEagerLoad`, a `load()` right after a `refresh()` could load nothing: a sibling's load had brought the relation, the refresh dropped it, and the load still took it for there, so `related()` after it threw.
- A save whose observer saved more of the same model and then threw, in a transaction that this rolled back, left the model taking the observer's columns for stored: saved again, with a retried transaction or later, it wrote only its own columns and the observer's were lost without a word. The next save writes them all. The same goes for what an `increment()` or a soft delete in such an observer wrote.
