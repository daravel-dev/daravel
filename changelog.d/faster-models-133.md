### Changed

- Models cost less CPU to read and to answer with. The models of a query share the column names of its result instead of holding a map each (on SQLite; the other databases follow with their drivers), and a model writes its JSON straight into the response, without the maps of `toJson`. Nothing has to be generated or changed, and the JSON is the same. A model that overrides `toJson` or `getAttr` is written through them, as before. When a model fails while it is written, by an accessor that throws for example, it is written a second time through its `toJson` for the error, so its accessors run twice.
- A page of `JsonResource`s costs about 30 % less CPU to answer with (50 models with a relation, without the database): what a resource resolves to is written from one list instead of a second map, and a `DateTime` in any JSON response is written without a string in between. The JSON is the same.

### Fixed

- A model changed after it was read, with an accessor that sets an attribute the model does not have yet, can be answered: writing its JSON failed the first time with a `ConcurrentModificationError`.
