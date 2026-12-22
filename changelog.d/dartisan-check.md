### Added

- `dartisan check` runs what a change must pass, in one command: the generated code (`request:sync`, `model:sync` and `names:sync` with `--check`), the project's lints, `dart format`, `dart analyze --fatal-infos` and the tests. A step that does not apply is named as skipped, with the reason (a database without any table of the models, for one; when only some are missing, the check fails and names the model and its table); the output of a step is shown only when it fails; the exit code is 0 only when none failed. `--json` prints one document with each step's status, duration and findings (file, line, message, and the command that fixes it), `--fix` runs the safe fixers (the sync commands, `lint --fix`, `dart format`) but changes no file with uncommitted changes: it names them, and `--force` goes on. `--no-tests` leaves the tests out. The global `dartisan` runs it without compiling the application, so code that does not compile is a finding. `mcp:serve --allow-write` offers it to agents outside production.

### Changed

- The CI file of a new project (`dartisan new`) copies `.env.example`, migrates and runs `dartisan check` in place of `dart format`, `dart analyze` and `dart test`, so it also checks the lints and the generated code.

- `dartisan lint --fix` also leaves uncommitted work alone in a repository inside the project (a submodule, a clone) and behind a symbolic link: git said nothing of those files, which counted as nothing to lose. A file behind a link out of the project needs `--force`.

### Upgrade notes

- Breaking: `package:dartisan_cli/dartisan_cli.dart` exports `CheckCommand`, and `check` is a command of dartisan: a project whose own command (`bootstrap/commands.dart`) is named `check` stops with "Duplicate command" until that command is renamed.
