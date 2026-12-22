### Added

- `dartisan api:breaking --against=<git ref|file.json>` names the API changes that break a client built for an older version, such as a mobile app people have not updated: a route or a response field removed, a new required field, a stricter rule, a login now needed. It compares the OpenAPI document of the application with the one in the file or committed at the ref; without a committed `openapi.json`, the ref's own `openapi:generate` writes it in a temporary git worktree with a copy of the current `.env` files, and both are removed in every case. `BREAKING` findings exit 1 (`--strict`: `WARNING` and `UNKNOWN` too), 2 means it could not compare. `--allow=<file>` holds accepted findings, each with a reason, and `--json` prints the result for a tool. Auth guards, `exists` and `unique`, `request.validate` in a handler and undeclared bodies are not in the documents, so a change there is not seen (guide: Flutter client, "Old versions of the app").

### Upgrade notes

- `package:dartisan_cli/dartisan_cli.dart` exports `ApiBreakingCommand`: an application class of that name clashes with it when both are imported.
- `dartisan` has a command `api:breaking`: a project that registers a command of that name in `bootstrap/commands.dart` has to rename it, or `dartisan` stops at the start with `Duplicate command "api:breaking"`.
