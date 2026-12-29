### Added

- `ModelDefinition(uniqueIds: {'public_id': .uuid, 'tracking': .ulid})`, the `uniqueIds()` of Laravel's `HasUuids` and `HasUlids`: columns besides the key that a new model gets a UUID or a ULID in when it is saved without one, before the `creating` event. `replicate` leaves them out of the copy, and `dartisan model:show --json` lists them.

### Changed

- A route that binds a model by a UUID or ULID key, or by a column of `uniqueIds`, answers 404 (or the route's `missing` handler) for a value that is not one without asking the database, as Laravel's `HasUniqueStringIds` does.
- A ULID that a model gets, as its `.ulid` key or in a column of `uniqueIds`, is in lower case, as Laravel's `HasUlids` writes it. `Str.ulid()` stays in upper case, as `Str::ulid()`.
- A `creating` observer sees the `.uuid` or `.ulid` key of the new model, as in Laravel. It was `null` there, so an observer that sets a key of its own only where there is none has to set it always.

### Upgrade notes

- Breaking: a `keyType: .ulid` key, the id of a new access token with a ULID key included, is written in lower case. Rows with the upper-case ids of before are found by them as before, and both may stand in one table. Where the database compares bytes (SQLite, PostgreSQL with the `C` collation) the new ids sort after the old ones. That is their order by age, except while both spellings are written to one table: by workers of the version before, or by a Laravel application, whose ids were in lower case all along. Order such a table by `created_at`. A pattern of your own that takes capitals only, in a route, a rule or a client, refuses every new key, and `KeyGenerator.ulid()` gives lower case too.
- Breaking: a model with `keyType: .uuid` or `.ulid` whose table holds keys of another shape is no longer found by them in a route: give it `keyType: .string` and set the keys.
- New public name: `ModelDefinition.uniqueIds`.
