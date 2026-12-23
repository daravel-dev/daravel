### Changed

- The container refuses the factory of a singleton what belongs to the request, job or command that runs when the singleton is first made: a `scoped` binding, a value of its `Scope` (`Scope.get`, `Scope.put`, `Request.current`, the user, the session, `Context`) and a locale it chose. The factory gets a `ScopeRequiredException` that names both bindings and the way from one to the other. Until now the singleton kept the value of the first request, and every later one got it. A singleton that keeps the container and asks when it is used works as before, and so do scoped services that use singletons.

### Added

- `Container.singleton(factory, keepsScoped: true)` lets one singleton keep what the first scope had. `ScopeRequiredException` has `singleton` and `path`.

### Upgrade notes

- Breaking: a singleton whose factory takes a scoped service, the request, the user or the session throws a `ScopeRequiredException` when a request, job or command is the first to ask for it, and so does one whose `extend` or `resolving` hook reads them, even without keeping anything. Register it with `scoped` instead of `singleton`, or give it the container (`c.singleton((c) => Reports(c))`) and call `container.make<Tenant>()` in the method that needs it. Where the value is the same for every request, `singleton(factory, keepsScoped: true)` keeps the old behaviour. Look for `singleton(` in `bootstrap/app.dart` and in your providers; a factory that calls `c()` hides the type it asks for, so read what the constructor takes.
- Upgrading can change what an application sees: `Container.singleton` has a named parameter `keepsScoped`, and `ScopeRequiredException` has `singleton` and `path`.
