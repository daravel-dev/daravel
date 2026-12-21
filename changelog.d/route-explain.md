### Added

- `dartisan route:explain <METHOD> <path> [--host=...] [--json]` (#871) explains route selection, parameter sources, evaluated constraints, bindings and middleware order. It identifies rejected routes, allowed methods, automatic `OPTIONS`, fallback and upstream forwarding. Exit code 0 means a route matched, even if binding would fail. Other outcomes exit with 1. The command is available through `mcp:serve`. See [Routing](docs/guide/routing.md#explaining-a-request) and [dartisan](docs/guide/dartisan.md#serve-test-and-build).
- `HttpKernel.explain(method, path, host:)` skips framework binding queries and custom resolvers. Full CLI boot and application-supplied `IdType.parse` functions can run queries. Bindings stop at a refused key, including when `missing()` handles it. Later middleware is marked `unreachable`. A scope that depends on a custom resolver is reported as `null`. The CLI adds `request.hostFrom` to `RouteExplanation.toJson()` and directs boot and shutdown messages to stderr in JSON mode, including output from detached tasks.
- `DetachedTasks.redirectStdout(output, body)` directs `print` and `stdout` to the given stream for the body and the detached work it starts.

### Upgrade notes

- New public names in `package:daravel/daravel.dart` and `package:daravel/http.dart`: `RouteExplanation`, `RouteOutcome`, `RouteRejection`, `RouteCandidate`, `RouteParameterSource`, `RouteParameterExplanation`, `RouteBindingExplanation`, `RouteMiddlewareSource`, `MiddlewareExplanation`, `MiddlewareOrigin` and `MiddlewareStatus`. `package:dartisan_cli/dartisan_cli.dart` now exports `RouteExplainCommand`. A file that imports one of them and another library with one of those names has to hide one of the two.
