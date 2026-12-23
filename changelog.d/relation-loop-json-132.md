### Fixed

- `toJson` of a model whose loaded relations lead back to it (`post.author`, `author.posts`) writes the model met again with its attributes and appends and without its relations, as Laravel does. It ended with a `StackOverflowError`.
