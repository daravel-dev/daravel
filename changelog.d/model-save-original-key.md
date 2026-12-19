### Fixed

- `Model.save()`, `delete()`, `forceDelete()`, `refresh()` and `fresh()` on a model that exists find its row by the key it was read or last saved with, as Laravel's `getKeyForSaveQuery()` and `getKeyForSelectQuery()` (`original[key] ?? getKey()`) do: `save()` writes a key changed on the model and not yet saved to that row, where before it updated, deleted or read the row that had the new key. A model that holds no such key (one made with `make()` and marked as existing) still goes by its current key (#837).
- A soft delete marks only `deleted_at` and `updated_at` saved, as Laravel's `runSoftDelete()` does: the model's other unsaved changes stay dirty, where before they were marked saved without being written.

### Upgrade notes

- A model whose key was changed and not saved now saves, deletes and reloads the row it was read as. Code that changed the key of a loaded model to write into another row must load that row instead; a key another row already has makes `save()` fail on the unique key, as in Laravel.
- After `delete()` on a soft-deletable model, its other unsaved changes stay dirty, and a later `save()` writes them.
