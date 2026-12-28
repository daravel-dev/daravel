### Added

- `SERVER_SWAP=true` lets a server of one process swap to a new release without a refused request, as one of `APP_PROCESSES` above 1 does (#447): a supervisor starts it on `APP_PORT` and the next release on `APP_PORT + 1`, and prints the `upstream` block of both. The `process` stores stay allowed. The supervisor is one more process, 25 MB for the compiled starter application on Windows. Off by default, and ignored where the code or `--processes` says how many processes run, and by `serve --watch`. `doctor` counts the connections of both releases.
