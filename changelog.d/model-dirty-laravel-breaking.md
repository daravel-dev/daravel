### Changed

- `Model.increment()` and `decrement()` on a model that does not exist and has no key throw a `StateError` (save it first). They wrote by the null key, which changed no row, while the model took the value and was marked saved. Laravel would raise every row of the table instead (#851).

### Upgrade notes

- Breaking: `increment()` or `decrement()` on an unsaved model without a key now throws a `StateError` instead of changing only the model. Save the model first, or set the attribute and `save()` it. A model with a key that does not exist is still written by that key.
