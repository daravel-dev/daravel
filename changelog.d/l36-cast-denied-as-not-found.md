### Added

- A policy can answer 404 in place of 403, so that a stranger is not told that the row exists: `AuthResponse.denyAsNotFound([message, code])` and `AuthResponse.denyWithStatus(status, [message, code])`, as Laravel's `Response::denyAsNotFound()` and `denyWithStatus()`. `Gate.authorize`, `Mw.can`, hooks and a form request that awaits `Gate.authorize` answer with that status, and `AuthResponse.status` tells it after `Gate.inspect`. Without a message the body says what the status is called (`Not Found`). `AuthorizationException.withStatus(404)` does the same for code that throws.

### Changed

- An `AuthorizationException` that a policy, an ability or a hook throws is its answer, as in Laravel: `Gate.allows` returns `false`, `Gate.denies` `true`, and `Gate.inspect` the denial with its message, code and status.

### Upgrade notes

- `Gate.allows`, `Gate.denies`, `Gate.check`, `Gate.any`, `Gate.none` and `Gate.inspect` no longer let an `AuthorizationException` of a policy through: they answer that it is denied. `Gate.authorize` throws it as before, but as a new exception with the same message, code and status.
- New public names: `AuthResponse.denyAsNotFound`, `AuthResponse.denyWithStatus`, `AuthResponse.status`, `AuthorizationException.withStatus`, `AuthorizationException.hasStatus`.
