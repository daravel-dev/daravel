### Added

- `bin/server serve:swap` tells a deploy whether the new release took over (#447): it sends the running server of `APP_PROCESSES` its `SIGHUP`, waits until the swap is over, prints one line and ends with 0 when the new release serves, with 1 when the swap was rolled back or refused, or started the release before again (the line says why), and with 2 when no such server runs there, it is stopping, the new release has exited since, or the time is up (`--timeout=<seconds>`). It is part of every compiled server whose `bin/server.dart` hands its arguments to `serveWith`, so a server without `dartisan` has it; `dartisan serve:swap` does the same in a checkout. The running server keeps `storage/framework/server-<port>.json` for it, which every release has to share. `doctor --live` finds the server by it after a swap, when it is on the other ports. A `bin/server.dart` that does not hand its arguments on starts a second server instead; on Linux that is refused with 64.

### Changed

- The embedded queue, scheduler and workers of a release that a swap starts, with `APP_PROCESSES` too, begin once it has taken over, and never when it is rolled back (#447). They began with its process before, beside those of the release that served.

### Fixed

- A server of `APP_PROCESSES` that was started as `./bin/server` in the directory of the `current` symlink swaps to the release that `current` leads to now. It started the release before again, and logged the swap as done. The log now names the program that a swap started.

### Upgrade notes

- `ServeSwapCommand` is a new public name of `package:dartisan_cli`. A server with `APP_PROCESSES` above 1 or `SERVER_SWAP=true` writes `server-<port>.json` and `server-<port>.lock` to `storage/framework`; one that cannot runs as before, with a warning in the log. A server that was started by an earlier version has no such file, so the first deploy of 1.36.0 takes a restart.
