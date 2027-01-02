### Fixed

- `Storage.append` on a disk that fills up leaves the file as it was. A part of the new entry stayed in it, and the next one came behind that part.
- `key:generate`, `env:encrypt` and `env:decrypt` on a full disk leave the file as it was, and none where there was none. They cut off the end of the `.env` (or the encrypted file) that they wrote over.
- On Linux and macOS a server whose output goes to a file (`server >> server.log`, `StandardOutput=append:` of systemd) logs on there once a full disk has room again, and says on stderr that it could not. The first line that could not be written was the end of the log, for every isolate and with `APP_PROCESSES` every process, until the next start.
- On Linux and macOS, what a program writes to stderr after whoever read it is gone is dropped, as it is with stdout.
