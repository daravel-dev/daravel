### Changed

- Models cost less CPU to read and to answer with. The models of a query share the column names of its result instead of holding a map each (on SQLite; the other databases follow with their drivers), and a model writes its JSON straight into the response, without the maps of `toJson`. Nothing has to be generated or changed, and the JSON is the same. A model that overrides `toJson` or `getAttr` is written through them, as before. When a model fails while it is written, by an accessor that throws for example, it is written a second time through its `toJson` for the error, so its accessors run twice.

### Fixed

- A model changed after it was read, with an accessor that sets an attribute the model does not have yet, can be answered: writing its JSON failed the first time with a `ConcurrentModificationError`.
