### Upgrade notes

- `SIGTERM` or `SIGINT` while a server still boots no longer ends the process at that moment: the provider that is booting finishes first, and what had booted is released, for up to `SHUTDOWN_TIMEOUT`. The exit code is 0, where it was that of the signal (143 in a shell). A second signal ends the process at once (#1037).

### Fixed

- A stop asked for while a server boots releases what had booted: the providers' `shutdown()` and the `withShutdown` hooks did not run when `SIGTERM` came before the port was bound. With several isolates or processes the server also ended with an unhandled `StateError` and exit code 255; it ends with 0 now. A process of `APP_PROCESSES` whose supervisor dies while it boots stops too, also when its boot hangs (#1037).
- `Application.shutdown()` during the boot waits for the release as at any other time, also for a hook that needs more than ten seconds, and throws its first failure. It was held to the limits of a failed start, and the failure was only logged (#1040).
