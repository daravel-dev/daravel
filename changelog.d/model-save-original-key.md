### Added

- `Model.keyForSaveQuery`: the key a model that exists finds its row by (Laravel's `getKeyForSaveQuery()`), the one it was read or last saved with, or its current key when it holds none; for code that cleans up after a delete (#837). `model:sync` writes no accessor of that name.

### Changed

- `Model.increment()` and `decrement()` on a model that exists refuse `extra` that writes the primary key with an `ArgumentError`, as they refuse incrementing it: by its name in any case, with its table (`counters.id`), as a JSON path into it (`id->field`) and, on SQLite, as `rowid`, `_rowid_` or `oid` (these names are refused as the incremented column too). Laravel marks only the incremented column saved, so the model would go on naming a row that no longer has its key; before, the key was written and the model kept the old one. `extra` is copied when the call starts, so a cast or mutator that adds to the caller's map changes neither the check nor the write.

### Fixed

- `Model.save()`, `delete()`, `forceDelete()`, `refresh()` and `fresh()` on a model that exists find its row by the key it was read or last saved with, as Laravel's `getKeyForSaveQuery()` and `getKeyForSelectQuery()` (`original[key] ?? getKey()`) do: `save()` writes a key changed on the model and not yet saved to that row, where before it updated, deleted or read the row that had the new key. A model that holds no such key (one made with `make()` and marked as existing) still goes by its current key (#837).
- A soft delete marks only `deleted_at` (and `updated_at` with timestamps) saved, as Laravel's `runSoftDelete()` does: the model's other unsaved changes stay dirty, where before they were marked saved without being written.
- `daravel_permission`'s `Role.delete()` and `Permission.delete()`, `daravel_medialibrary`'s clean-up (`deleteAllMedia()`, `clearMediaCollectionExcept()`, the files `Media.removeFiles()` deletes and the loaded `media` relation), the `subject_id` `daravel_activitylog` records and `daravel_test`'s `assertModelExists()`, `assertModelMissing()`, `assertSoftDeleted()` and `assertNotSoftDeleted()` go by the same key, so a model whose key was changed and not saved no longer clears the assignments, media or files of the row that has the new key, logs that row as the subject or has that row checked.
- `Role.delete()` and `Permission.delete()` clear the role's or permission's assignments only when the row was deleted: a delete that an observer cancels, or of a model that does not exist, returns `false` and keeps them, where before they were cleared all the same.

### Upgrade notes

- A model whose key was changed and not saved now saves, deletes and reloads the row it was read as. Code that changed the key of a loaded model to write into another row must load that row instead; a key another row already has makes `save()` fail on the unique key, as in Laravel.
- After `delete()` on a soft-deletable model, its other unsaved changes stay dirty: `restore()` saves through `save()` and writes them then, a changed key included (which fails on the unique key when another row has it), as does a later `save()`.
- `increment('hits', 1, {'id': newId})` now throws: change a key with `save()`. A model with a column named `key_for_save_query` gets no `model:sync` accessor for it: read it with `getAttr('key_for_save_query')`, and remove an accessor `model:sync` wrote for it before, which would now hide `Model.keyForSaveQuery`.
