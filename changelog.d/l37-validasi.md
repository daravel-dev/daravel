### Upgrade notes

- `Validator.validated()` throws the `ValidationException` of a run that failed, as in Laravel, where it gave the refused input. Before a run it runs the rules, as there; where a rule has to wait (`unique`, `exists`, `active_url`) or there is an `after` hook, it is a `StateError`: await `validate()`. `validate()`, `request.validate` and form requests are as before.
- `exists` and `unique` ask the database for `false`, as the text `0`, as Laravel does. `unique` lets a `false` through only when no row holds it, and `exists` takes one that a row holds.

### Fixed

- `Validator.validate()` gives the data that its own run read. When the next `validate()` of the same validator began, or the input was changed, before the caller of the first went on, the first gave the data of the second, with a field in it that its own run had left out.
- `Validator.validated()` after a failed run gave the values that the rules had refused.
- `exclude` and the others leave a field out of a map whose type does not say that its keys are texts (a `Map<Object?, Object?>` or `Map<dynamic, dynamic>` from `FormRequest.prepare`) too: it stayed in `validated()`, and later rules saw it.
- `exists` refused every `false` and `unique` let every one through, whatever the table held.
- `exists:users,NULL,active,1` looks in the column named like the field, as in Laravel and as `unique` did; it asked for a column `NULL`.
- `ValidatedData.integer`, `maybeInteger`, `list<int>` and a `Field<int>` refuse a number beyond 64 bits (`1e20` under `numeric`), which they gave as 9223372036854775807.
