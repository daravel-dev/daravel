### Fixed

- `dartisan client:flutter` keeps what the metadata says of a field: an element of a list that may be `null` is `int?` (`List<int?>`, in a model and in an input with `scores.*: nullable`), and an answer whose schema may be `null` is `User?`; both threw when the `null` came. Two objects with the same `title` of which Dart has to make different classes (another field, another type, `null` in another place) are two, `Tag` and `Tag2`, and a note names them; the second was read as the first. A `$ref` to a schema that `.returns(name: ...)` registers is that model, also inside itself; so is one that only has that `title`, as before.
- `dartisan client:flutter` writes a client that compiles for fields called `to_json`, `to_string`, `runtime_type` or `hash_code` (`toJsonValue`, …), `rules` or `validate` in an input, `files` in one with a file, two keys that make one name (`first_name` and `firstName`), and a `$ref` that names nothing (`Object?`, and a note says so).

### Upgrade notes

- Breaking: a client that `dartisan client:flutter` generates again can have other types, where the metadata says that an element of a list or a whole answer may be `null` (`List<int?>`, `Future<User?>`), or where two objects with one `title` differ in a field, its type or whether it may be `null` (`Tag2`). The application that uses the client then has to handle the `null`, or name the class; the API itself is the same.
