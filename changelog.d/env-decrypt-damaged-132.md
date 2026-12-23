### Fixed

- `EnvironmentEncrypter.decrypt`, and with it the boot and `dartisan env:decrypt`, answers a damaged or empty `.env.encrypted` with a `DecryptException`. It could read as an environment without variables, and `env:decrypt` then wrote an empty `.env`.

### Upgrade notes

- Breaking: an application that has a decryption key no longer boots when its `.env.encrypted` holds no variable (empty, or comments only): delete the file. `env:encrypt --readable` refuses to write one.
