### Added

- `Cast.encrypted` and `Cast.encryptedJson`, Laravel's `encrypted` and `encrypted:array`, `encrypted:json`, `encrypted:collection` and `encrypted:object` casts: the column holds what `Crypt.encryptString` writes, so a Laravel application with the same `APP_KEY` reads it and the other way round, in AES-256-CBC and AES-256-GCM. A value that cannot be decrypted throws a `DecryptException` when the attribute is read, not when the row is loaded. `isDirty` compares the decrypted values; with `APP_PREVIOUS_KEYS` a value set again is saved with the key of now, as in Laravel. `dartisan model:sync` and `model:show` know both.
- A JSON path into an encrypted column (`user['medical->blood'] = 'O'`, also in `fill`, `forceFill`, `update` and `increment`'s `extra`) is set in the decrypted value, which is encrypted again whole, as Laravel's `fillJsonAttribute` does. Where the column holds a text or a number that is an `ArgumentError`, and on a model that was read without the column a `MissingAttributeException`; Laravel writes the path alone and loses the rest.
- `increment` and `decrement` of an encrypted column, on a model and on its query, are an `ArgumentError` before anything is sent: the database would add to the encrypted text. So is a JSON path into such a column in a query's `update`, or in the `extra` of its `increment`, which the database would write as plain text.
- `Encrypter.encryptStringSync` and `decryptStringSync` do the work of `encryptString` and `decryptString` before they return, for texts of the size of a column.
- `daravel_activitylog` logs an encrypted attribute that cannot be decrypted as its stored text. The save that replaces such a value, and the delete of its row, no longer throw a `DecryptException`.

### Upgrade notes

- Breaking: new public names: `EncryptedCast` and `StringEncrypter`, which `Encrypter` implements and the container gives the casts. A `switch` over the sealed `Cast` without a default needs a case for `EncryptedCast`.
