### Changed

- `Model.increment()` and `decrement()` on a model that does not exist and has no key throw a `StateError` (save it first). They wrote by the null key, which changed no row, while the model took the value and was marked saved. Laravel would raise every row of the table instead (#851).
- `Model.save()` with nothing dirty keeps `getChanges()` and `wasChanged()` from the last write, as Laravel does; it emptied them before (#851).

### Upgrade notes

- Breaking: `increment()` or `decrement()` on an unsaved model without a key now throws a `StateError` instead of changing only the model. Save the model first, or set the attribute and `save()` it. A model with a key that does not exist is still written by that key.
- Breaking: after a `save()` that writes nothing, `getChanges()` and `wasChanged()` still report the save before it instead of nothing. Code that reads them after a save to learn whether that save wrote should check the `save()` call's dirty state first (`isDirty()` before saving).
