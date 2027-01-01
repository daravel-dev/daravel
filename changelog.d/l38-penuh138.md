### Fixed

- `Storage.append` on a disk that fills up leaves the file as it was. A part of the new entry stayed in it, and the next one came behind that part.
- `key:generate`, `env:encrypt` and `env:decrypt` on a full disk leave the file as it was, and none where there was none. They cut off the end of the `.env` (or the encrypted file) that they wrote over.
