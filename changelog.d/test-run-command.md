### Added

- daravel_test: `dartisan(app, commands, args)`, and `db.dartisan(commands, args)` on `refreshDatabase`, run a `dartisan` command in the test's application, in process, and return a `CommandResult` with its exit code, its stdout and its stderr (Laravel's `$this->artisan()`). The command sees the test's rows, transaction, fakes and clock. `assertExitCode`, `assertSuccessful`, `assertFailed`, `expectsOutput`, `doesntExpectOutput`, `expectsOutputToContain`, `doesntExpectOutputToContain`, `expectsErrorOutput`, `expectsErrorOutputToContain`, `doesntExpectErrorOutput` and `expectsTable` fail with the expected text and both outputs. Answers to the command's questions are given before it runs with `expectsQuestion`, `expectsConfirmation` and `expectsChoice`, in the order it asks; a question that was not expected fails the test where it is asked, one never asked when the command ends. A usage error is exit code 64, as with `dartisan`; any other exception reaches the test (#533).
- dartisan_cli: `ask`, `secret`, `confirm` and `choice` on `DaravelCommand` (Laravel's `$this->ask()` and its siblings), from the `ConsolePrompts` mixin, which a plain `Command<int>` can mix in. The question goes to stdout and the answer is a line of stdin; an empty answer or the end of input is the default (#533).

### Changed

- dartisan_cli: `DaravelCommand.withApp` and `withAppForInspection` use an application that `createApp` returns already booted as it is, and leave it running instead of booting it again and shutting it down; its owner shuts it down. An application that is not booted is booted and shut down as before (#533).

### Upgrade notes

- `dartisan`, `PendingCommand` and `CommandResult` are new public names of `package:daravel_test/daravel_test.dart`, and `ConsolePrompts` of `package:dartisan_cli/dartisan_cli.dart`: a file that imports one of them and another library with one of those names has to hide one of the two. A subclass of `DaravelCommand` that declares its own `ask`, `secret`, `confirm` or `choice` with another signature no longer compiles: rename it, or drop it for the one it inherits.
- daravel_test depends on `package:args`.
