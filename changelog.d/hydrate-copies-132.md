### Fixed

- `hydrateFrom` and `ModelDefinition.hydrate` copy the bytes, lists and maps of a row you give them, so an edit of the row afterwards is no change of the model.
