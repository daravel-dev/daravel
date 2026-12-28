### Added

- A policy can answer 404 in place of 403, so that a stranger is not told that the row exists: `AuthResponse.denyAsNotFound([message, code])` and `AuthResponse.denyWithStatus(status, [message, code])`, as Laravel's `Response::denyAsNotFound()` and `denyWithStatus()`. `Gate.authorize`, `Mw.can`, hooks and a form request that awaits `Gate.authorize` answer with that status, and `AuthResponse.status` tells it after `Gate.inspect`. Without a message the body says what the status is called (`Not Found`). `AuthorizationException.withStatus(404)` does the same for code that throws. A status outside 400 to 599 is an `ArgumentError`. A denial of 500 or more is answered and not logged as an unhandled exception, as in Laravel, whose handler reports no `AuthorizationException`; a reporter of `withExceptions` hears of it. `daravel_pulse` does not count it among the exceptions, and an MCP tool, resource or prompt tells its message.

### Changed

- An `AuthorizationException` that a policy, an ability or a hook throws is its answer, as in Laravel: `Gate.allows` returns `false`, `Gate.denies` `true`, and `Gate.inspect` the denial with its message, code and status.
- What a `Gate.after` hook returns counts only where nothing else answered, as in Laravel (`$result ??= $afterResult`): an ability that is not defined, or a callback or policy method that returned `null` or is not written. It used to replace the answer, so a hook that returned `result.allowed` turned a 404 of the policy into a 403.
- The methods of `Policy` that are not overridden return `null` in place of `false`: still denied, unless an `after` hook allows it.

### Upgrade notes

- Breaking: a `Gate.after` hook no longer replaces an answer. One that returned `false`, or a denial, to take a permission back no longer does: move it to `Gate.before`, or the action is allowed. One that returned `true` over a policy's `false` no longer allows it either. Look for them with `git grep -nE "(gate|Gate)\.after\("`.
- Breaking: `Gate.allows`, `Gate.denies`, `Gate.check`, `Gate.any`, `Gate.none` and `Gate.inspect` no longer let an `AuthorizationException` of a policy through: they answer that it is denied. `Gate.authorize` throws it as before, but as a new exception with the same message, code and status.
- New public names: `AuthResponse.denyAsNotFound`, `AuthResponse.denyWithStatus`, `AuthResponse.status`, `AuthorizationException.withStatus`, `AuthorizationException.hasStatus`.
