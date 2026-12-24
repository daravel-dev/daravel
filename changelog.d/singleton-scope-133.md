### Changed

- The container refuses the factory of a singleton what belongs to the request, job or command that runs when the singleton is first made: a `scoped` binding, a value of its `Scope` (`Scope.get`, `Scope.put`, `Request.current`, the user, the session, `Context`) and a locale it chose. The factory gets a `ScopeRequiredException` that names both bindings and the way from one to the other. The same holds for the registration of a deferred provider. Until now the singleton kept the value of the first request, and every later one got it. A singleton that keeps the container and asks when it is used works as before, and so do scoped services that use singletons.
- What the factory of a singleton starts and leaves running (an `async` body after its first `await`, a timer, a stream) has no scope: it finds no scoped service, no `Request.current` and no request id for its log lines, and is not cancelled with the request that asked first. It ran in the scope of that request.
- A singleton that is a `Future` is forgotten when it fails, and the next that asks builds it again. It was kept, and every later request waited for ever for its error. `Application.buildSingletons()` and `dartisan doctor` give each such future five seconds to fail, and name it.
- A deferred provider whose `register` throws runs again for the next that asks. It was gone, and its types were not bound.

### Added

- `Container.singleton(factory, keepsScoped: true)` lets one singleton keep what the first scope had. `ScopeRequiredException` has `singleton` and `path`.
- `dartisan doctor` makes every registered singleton in a request of its own and fails for each that takes what belongs to one request, by name and with the way out. `Application.buildSingletons()` answers the same to a test of the application.

### Upgrade notes

- Breaking: a singleton whose factory takes a scoped service, the request, the user or the session throws a `ScopeRequiredException` when a request, job or command is the first to ask for it, and so does one whose `extend` or `resolving` hook reads them, even without keeping anything. So does an `async` factory that asks for one after an `await`: let the method that uses it ask. Register it with `scoped` instead of `singleton`, or give it the container (`c.singleton((c) => Reports(c))`) and call `container.make<Tenant>()` in the method that needs it. Where the value is the same for every request, `singleton(factory, keepsScoped: true)` keeps the old behaviour. To find them all before a request does, run `dartisan doctor` with the new version: it fails for each by name. Or test it: `(await app.buildSingletons()).values.whereType<ScopeRequiredException>()` is empty. No middleware runs for either: read yourself what `doctor` notes as not built (a singleton that asks for `Session` by its type is there), and the factories that ask for a session, a user, a locale or a `Context` value only when there is one (`git grep -n "singleton[(<]"`).
- Upgrading can change what an application sees: `dartisan doctor` runs the factory of every singleton, also in front of a deploy. One that connects or starts something does so there.
- Upgrading can change what an application sees: `Container.singleton` has a named parameter `keepsScoped`, and `ScopeRequiredException` has `singleton` and `path`.
