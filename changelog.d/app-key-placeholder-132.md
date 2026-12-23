### Changed

- An `APP_KEY` that is one byte repeated 32 times, such as `base64:AAAA...A=`, is a placeholder and stops the boot with a message that names `dartisan key:generate --force`. With `APP_ENV=testing` it logs a warning. In `APP_PREVIOUS_KEYS` such a key still decrypts, and boot logs a warning with its position. `dartisan adopt` refuses it too.

### Upgrade notes

- Breaking: an application whose `APP_KEY` is one byte repeated 32 times does not boot, except with `APP_ENV=testing`. If stored data was encrypted with that key, first copy it to `APP_PREVIOUS_KEYS`, and remove it once the data is encrypted again. Then run `dartisan key:generate --force`, which replaces the key. A test that boots with another `APP_ENV` needs another key.
