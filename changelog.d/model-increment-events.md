### Changed

- `Model.increment()` and `decrement()` fire `updating` before the write and `updated` after it, as Laravel's `increment()` does on a model that exists: an observer that returns `false` from `updating` cancels the write (the call returns 0 and the model keeps the new values unsaved). Before, observers never saw these writes. `saving` and `saved` still do not fire, and the row is still written by the key the model had when the call began, without global scopes, as `save()` writes it and as Laravel does (#485).
- `Model.increment()` and `decrement()` set `updated_at` as `save()` does (an `updated_at` given in `extra` is written as given), write the values of `extra` as the model holds them (after set mutators and casts), name in `getChanges()` the columns that changed, leave the model's other unsaved changes unsaved for the next `save()` (before, they were marked saved without being written), and leave the model as it was when the write fails.

### Upgrade notes

- An observer that calls `increment()` or `decrement()` on the model it observes now sees that write too: from `updating` or `updated`, it calls itself again for ever. Run such an increment in `model.withoutEvents(() => model.increment(...))`, which is also how to keep any increment quiet.
