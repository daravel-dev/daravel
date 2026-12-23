### Fixed

- A model read without its key (`select(['title'])`) no longer writes to another row: once a key was set on it, `save()`, `delete()`, `forceDelete()`, `refresh()` and `increment()` took the row of that key, as in Laravel. They throw a `MissingAttributeException` that names the column. `keyForSaveQuery` is null for such a model.

### Upgrade notes

- Breaking: `save()` with a change, `delete()`, `forceDelete()`, `restore()`, `refresh()`, `fresh()` and `increment()` of a model that was read without its key throw a `MissingAttributeException`. Without a key set on the model they reached no row before, and `save()` and `delete()` answered `true`. Add the key to the `select` the model is read with.
