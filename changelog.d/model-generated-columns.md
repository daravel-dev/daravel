### Added

- `ModelDefinition(generated: [...])` names a model's generated columns, which the database computes and refuses a value for. Saves leave them out of the insert and the update, and mass assignment ignores them, whatever `fillable` and `guarded` say and without a `MassAssignmentException`, so `create(other.toMap())` works. The model still reads them; they are never dirty, `getChanges()` and `replicate()` leave them out, and a save drops a value set on the model for one (`refresh()` reads what the database computed). The model's `increment()`/`decrement()` and a model query's bulk `update()`, `increment()` and `decrement()` throw an `ArgumentError` for one before anything is written, also when it is named with the model's table, a JSON path or other letter case (`people.full_name`, `meta->x`). Names compare in any letter case. `ModelDefinition.isGenerated(key)` says whether a key is one of them, and `isFillable` is false for them (#904).
- `dartisan model:sync` writes `static const List<String> generatedColumns` into a model whose table has generated columns. It warns when the model's definition does not pass `generated: User.generatedColumns`, or passes a list of other columns (#904).
- An auto-increment key cannot be generated: `id().storedAs(...)` and `id().virtualAs(...)` are an `ArgumentError`, like a default on a generated column (#904).

### Fixed

- SQLite: when a table rebuild cannot read the expression of a generated column from the `CREATE TABLE` statement, it throws a `StateError` before it writes anything. Before, the rebuilt table silently lost the column (#904).

### Upgrade notes

- A SQLite migration whose table rebuild silently dropped a generated column with an expression Daravel could not read now fails with a `StateError` instead. Drop the column in the same change (the rebuild then leaves it out), or first, and add it again.
