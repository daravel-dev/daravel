### Added

- `dartisan upgrade` names what 1.38 changes and no compiler reports: queued mailables with a `queue`, `connection` or `delay` of their own, scripts and scheduled tasks that run `dartisan down`, and where a server with `APP_PROCESSES` above 1 or `SERVER_SWAP=true` is set up, which must be stopped before the new one starts. For 1.37 it names the scripts with `migrate:rollback --step`. It reads shell scripts, CI and container files, units and `.env` files for that.
- The start of an application warns of a `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_CONNECTION` or `MAIL_MAILER` that nothing has registered, with the names there are, and so does `dartisan doctor`. A name that was mistyped came out with the first request that used it, as a `500`; rate limits went on without a word but one in the log, counted by each server for itself.

### Changed

- `dartisan db:transfer` reads all tables of the source in one transaction, as they were when the copy began, as `pg_dump` and `mysqldump --single-transaction` do. Each chunk was a query of its own: an order written meanwhile could come without its customer, and the copy then failed at a foreign key, or on MySQL brought the order alone. The application goes on writing; what it writes after the start is not copied. While a long copy runs, a migration or a `TRUNCATE` of a table that is copied waits for it on PostgreSQL, and on MySQL once that table was read; whoever writes to a SQLite file that cannot be in WAL mode waits too, and the command says so.

### Upgrade notes

- `bin/server` that cannot start (its port is taken, a server of the application runs already, a setting is wrong, a provider does not reach its database) writes one line, `Error: …`, to stderr and ends with exit code 1, as `dartisan serve` does; it was `Unhandled exception:` with a stack trace and 255. `DARAVEL_DEBUG=true` adds the trace. So does every program that hands its arguments to `Application.serveWith(arguments:)`, an empty list too: the error is no longer thrown there. A `bin/server.dart` that catches the error itself, to report it or to end with another code, therefore gets the exit code 1 back and no error. To hear of it as before, let it call `serveWith(createApp)` without `arguments:` when `args` is empty: there the error is thrown.
- `daravel_test`: `refreshDatabase` takes `Http.fake()` and `Http.preventStrayRequests()` out after the test that called them, as the other fakes. A test that relied on the stubs of the test before it fakes for itself, in a `setUp`, or in a `setUpAll`, whose stubs stay.

### Fixed

- `dartisan build --no-sqlite` waits for another build of the same project, and a build waits for one with `--no-sqlite` (two that keep SQLite go on side by side). Each wrote into the `pubspec.yaml` that both read, and the first to end took the setting out while the other one compiled: a server could look for a SQLite library that was not in its bundle, or come without the one it needs. Where no lock can be had (the lock file is another user's), it says so and builds.
- A task that the scheduler before it had begun in the same minute (a deploy, a restart) was skipped without a word by the new one. It is told now like any other: `ScheduledTaskSkipped` with reason `another scheduler`, and `SKIPPED (another scheduler)` in the output of `schedule:work`.
- `withUpstream`: when a global middleware had read a multipart form (`request.all()`, `input`, `file`) or `bodyStream()` of a request that goes on to Laravel, its body was gone: one sent without a length arrived empty, without a word, and any other was a `502` without a reason. Laravel gets nothing now, the answer is a `500`, and the log names the cause and what to do: `await request.bytes()` first keeps the body. JSON and urlencoded bodies went on as they came, and do.
- `daravel_test`: with `refreshDatabase`, `Http.fake()` of one test no longer answers the requests of the next tests of the file, nor do the stubs that a test adds to those of its `setUpAll`.
- `dartisan serve` on a port that is taken ends with one line and exit code 1; it was a stack trace and 255.
