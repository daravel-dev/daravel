### Changed

- `Model.increment()` and `decrement()` on a model that does not exist and has no key throw a `StateError` (save it first). They wrote by the null key, which changed no row, while the model took the value and was marked saved. Laravel would raise every row of the table instead (#851).
- `Model.save()` with nothing dirty keeps `getChanges()` and `wasChanged()` from the last write, as Laravel does; it emptied them before (#851).
- `Model.save()` that inserts leaves `getChanges()` and `wasChanged()` as they were, as Laravel does: empty on a new model, in a `created` observer too. They held every inserted attribute before (#851).
- `Model.save()` that inserts stamps `created_at` and `updated_at` only when the model did not set them, as Laravel does; one set to `null` stays `null`. It stamped a null one before (#851).
- `Model.replicate()` copies the loaded relations (the same related models, in a map of the copy's own), copies `deleted_at` on a model without soft deletes, and leaves out the `laravel_through_key` alias of a has-many-through read, as Laravel does (#851).

### Upgrade notes

- Breaking: `increment()` or `decrement()` on an unsaved model without a key now throws a `StateError` instead of changing only the model. Save the model first, or set the attribute and `save()` it. A model with a key that does not exist is still written by that key.
- Breaking: after a `save()` that writes nothing, `getChanges()` and `wasChanged()` still report the save before it instead of nothing. Code that reads them after a save to learn whether that save wrote should check the `save()` call's dirty state first (`isDirty()` before saving).
- Breaking: after an insert, `getChanges()` is empty and `wasChanged()` is false, also inside a `created` observer. Code that read the inserted values from them should read `attributes` (or `getAttr`), and code that told an insert by them should use `wasRecentlyCreated`.
- Breaking: an insert keeps a `created_at` or `updated_at` the model set to `null`, so the row holds `NULL` there. Leave the attribute unset to have it stamped, or set the time yourself (`Clock.now()`).
- Breaking: `replicate()` now gives the copy the source's loaded relations, so it serializes them too and shares the related models with the source. On a model without soft deletes it also copies `deleted_at`. Pass `except: ['deleted_at']` to leave that column out; there is no switch for the relations, so load the copy's relations again (`fresh()` after saving) when they must be its own.
