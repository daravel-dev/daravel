### Fixed

- Scout: a `searchableEmbeddingColumn` written with its table (`posts.embedding`) is left out of the text search, and `makeSearchable` sets the model's `embedding`. The column was searched as text, which PostgreSQL refuses.
- Scout: `hybrid()` refuses a weight that is not a finite number, and a search a minimum similarity of `double.nan`. The results came in no order that means anything.
