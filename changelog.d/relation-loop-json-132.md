### Fixed

- `toJson` of a model whose loaded relations lead back to it (`post.author`, `author.posts`) ends with an error that names the relations, not with a `StackOverflowError`. Hide one side, or answer with a `JsonResource`.
