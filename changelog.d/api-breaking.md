### Added

- `dartisan api:breaking --against=<git ref|file.json>` names the API changes that break a client built for an older version, such as a mobile app people have not updated: a route or a response field removed, a new required field, a stricter rule, a login now needed. It compares the OpenAPI document of the application with the one in the file or committed at the ref; without a committed `openapi.json`, the ref's own `openapi:generate` writes it in a temporary git worktree with a copy of the current `.env` files, and both are removed afterwards, also after an error or Ctrl-C (not when the command itself is killed, as with `SIGKILL`). `BREAKING` findings exit 1 (`--strict`: `WARNING` and `UNKNOWN` too), 2 means it could not compare. `--allow=<file>` holds accepted findings, each with a reason, and `--json` prints the result for a tool. Auth guards, WebSocket routes, `request.validate` in a handler, undeclared bodies and most rules (such as `required_if`, `after`, `exists` and `unique`) are not in the documents, so a change there is not seen (guide: Flutter client, "Old versions of the app").

### Upgrade notes

- `package:dartisan_cli/dartisan_cli.dart` exports `ApiBreakingCommand`: an application class of that name clashes with it when both are imported.
- `dartisan` has a command `api:breaking`: a project that registers a command of that name in `bootstrap/commands.dart` has to rename it, or `dartisan` stops at the start with `Duplicate command "api:breaking"`.
- Breaking: `openapi:generate`, `/docs/api`, the input schemas of MCP tools and `client:flutter` now say what the validator already did: a parent is required when a named field below it is (`address` with `'address.city': 'required'`, also as a query parameter), and then it is not nullable; a field with `present`, `accepted` or `declined` is required; `digits` and `digits_between` give a `pattern`. No request is answered differently. After the next `client:flutter`, such a field is a `required` parameter of the generated input class (unless it is itself `nullable`, as with `present|nullable`), so an application that left it out, and got a 422, no longer compiles until it passes it. A committed `openapi.json` changes with the next `openapi:generate`.

### Fixed

- The OpenAPI document and the schemas from `rulesToJsonSchema` called a parent optional when a field below it is required (`'address.city': 'required'`), while the server answers 422 without it. The same for a field with `present`, `accepted` or `declined`, and `digits` was not in the document at all.
