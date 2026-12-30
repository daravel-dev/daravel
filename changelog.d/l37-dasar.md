### Upgrade notes

- `Container`: `instance`, `singleton`, `bind` and `scoped` for a type that was made an `alias` before take the place of that alias, as in Laravel, where `make` went on to resolve the target of the alias and nobody heard of it. An application that registers a type a second time after `alias` and relied on the target staying removes the second registration.

### Fixed

- `Container`: a fake or another implementation that is registered for an aliased type is used instead of being ignored; what a request puts into its `Scope` under an aliased type (the tenant of that request) is what `make` gives in that request, where it gave the shared default; and `resolved` finds what was made through an alias, so a `withShutdown` hook that asks for it by the interface closes it.
- `Container.extend` of a singleton that is a `Future` holds when that future fails: it is built again for the next request, and was then used without the decorator.
