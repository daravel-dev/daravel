### Fixed

- `queue:restart`: a worker that could not read the signal as it began, because its cache store was away, ends at a restart that was asked for since then. It took the first signal it read for an old one, and went on with the old release.
- Validation: when other code changes the input while `exists` or `unique` waits for the database, the validated data hold the values that were checked. They could hold one that no rule had seen.
- Models: `refresh()` and `fresh()` of a model with a write that nobody has awaited yet (`note.update({...}); await note.refresh();`) read what it wrote. They gave the row as it was before.
