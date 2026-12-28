### Added

- `Cast.encrypted` and `Cast.encryptedJson`, Laravel's `encrypted` and `encrypted:array`, `encrypted:json`, `encrypted:collection` and `encrypted:object` casts: the column holds what `Crypt.encryptString` writes, so a Laravel application with the same `APP_KEY` reads it and the other way round, in AES-256-CBC and AES-256-GCM. A value that cannot be decrypted throws a `DecryptException` when the attribute is read, not when the row is loaded. `isDirty` compares the decrypted values; with `APP_PREVIOUS_KEYS` a value set again is saved with the key of now, as in Laravel. `dartisan model:sync` and `model:show` know both.
- `Encrypter.encryptStringSync` and `decryptStringSync` do the work of `encryptString` and `decryptString` before they return, for texts of the size of a column.

### Upgrade notes

- New public names: `EncryptedCast` and `StringEncrypter`, which `Encrypter` implements and the container gives the casts. A `switch` over the sealed `Cast` without a default needs a case for `EncryptedCast`.
