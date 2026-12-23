### Fixed

- `EnvironmentEncrypter.decrypt`, and with it the boot and `dartisan env:decrypt`, answers a damaged or empty `.env.encrypted` with a `DecryptException`. It could read as an environment without variables, and `env:decrypt` then wrote an empty `.env`.

### Upgrade notes

- Breaking: an application with a `.env.encrypted` that holds no variable (empty, comments only) and a decryption key no longer boots: delete the file. `env:encrypt --readable` refuses to write one.
