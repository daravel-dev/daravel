### Added

- `ModelDefinition(uniqueIds: {'public_id': .uuid, 'tracking': .ulid})`, the `uniqueIds()` of Laravel's `HasUuids` and `HasUlids`: columns besides the key that a new model gets a UUID or a ULID in when it is saved without one, before the `creating` event. `replicate` leaves them out of the copy, and `dartisan model:show --json` lists them.

### Changed

- A route that binds a model by a UUID or ULID key, or by a column of `uniqueIds`, answers 404 (or the route's `missing` handler) for a value that is not one without asking the database, as Laravel's `HasUniqueStringIds` does.

### Upgrade notes

- A model with `keyType: .uuid` or `.ulid` whose table holds keys of another shape is no longer found by them in a route: give it `keyType: .string` and set the keys.
- New public name: `ModelDefinition.uniqueIds`.
