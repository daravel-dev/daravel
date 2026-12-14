### Changed

- `BelongsTo`, `HasMany` and `HasOne` declared without a `foreignKey` keep the key they guess (`author_id`) instead of making it again, with a regular expression, each time it is read, as an eager load does at least once per model it loads: a read of `BelongsTo.foreignKey` went from about 370 ns to about 6 ns, and of `HasMany.foreignKey` from about 430 ns to about 5 ns, in an AOT microbenchmark. The key is still guessed again when the relation's name or definition changes. (#750)
