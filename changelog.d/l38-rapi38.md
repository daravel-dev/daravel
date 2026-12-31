### Upgrade notes

- `bin/server` that cannot start (its port is taken, a server of the application runs already, a setting is wrong, a provider does not reach its database) writes one line, `Error: …`, to stderr and ends with exit code 1, as `dartisan serve` does; it was `Unhandled exception:` with a stack trace and 255. `DARAVEL_DEBUG=true` adds the trace. So does every program that hands its arguments to `Application.serveWith(arguments:)`, an empty list too: the error is no longer thrown there. Without `arguments:` it is.
- `daravel_test`: `refreshDatabase` takes `Http.fake()` and `Http.preventStrayRequests()` out after the test that called them, as the other fakes. A test that relied on the stubs of the test before it fakes for itself, in a `setUp`, or in a `setUpAll`, whose stubs stay.

### Fixed

- `daravel_test`: with `refreshDatabase`, `Http.fake()` of one test no longer answers the requests of the next tests of the file, nor do the stubs that a test adds to those of its `setUpAll`.
- `dartisan serve` on a port that is taken ends with one line and exit code 1; it was a stack trace and 255.
