### Upgrade notes

- `bin/server` that cannot start (its port is taken, a server of the application runs already, a setting is wrong, a provider does not reach its database) writes one line, `Error: …`, to stderr and ends with exit code 1, as `dartisan serve` does; it was `Unhandled exception:` with a stack trace and 255. `DARAVEL_DEBUG=true` adds the trace. So does every program that hands its arguments to `Application.serveWith(arguments:)`, an empty list too: the error is no longer thrown there. Without `arguments:` it is.

### Fixed

- `dartisan serve` on a port that is taken ends with one line and exit code 1; it was a stack trace and 255.
