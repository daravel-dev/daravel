### Fixed

- `attach`, `detach`, `sync`, `syncWithoutDetaching` and `toggle` with models use the relation's `relatedKey`, as Laravel does: they took the primary key, so with a `relatedKey` of another column they wrote and removed the pivot row of another model. `updateExistingPivot` takes a model too.

### Upgrade notes

- Breaking: with a `relatedKey` other than the primary key, the pivot methods write that column of the models they are given. Pivot rows attached with models before hold the primary key instead: correct them. Code that passes keys itself is not affected.
