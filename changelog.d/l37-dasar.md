### Upgrade notes

- `Container`: `instance`, `singleton`, `bind` and `scoped` for a type that was made an `alias` before take the place of that alias, as in Laravel, where `make` went on to resolve the target of the alias and nobody heard of it. An application that registers a type a second time after `alias` and relied on the target staying removes the second registration.
- `withJobs`: the `configure` of every call runs, in order. Only that of the last call did; an application that calls it twice to replace the first one passes it once.
- The boot refuses an `UPSTREAM_SHADOW_SAMPLE` or `UPSTREAM_SHADOW_MAX_CONCURRENCY` that is no number (`1%`, `0,01`). It took them for unset: no request was compared, or four at a time.
- `Container.tryMake` throws when the type is registered and something it needs is not. It answered `null`, as for a type that nobody registered.
- Every call of `withEvents`, `withSchedule` and `withRateLimits` applies, in order, where only the last one did. An application that calls one of them twice with the same listeners or tasks runs them twice now: leave one call out. A second `withExceptions` still takes the place of the first.

### Fixed

- `Container`: a fake or another implementation that is registered for an aliased type is used instead of being ignored; what a request puts into its `Scope` under an aliased type (the tenant of that request) is what `make` gives in that request, where it gave the shared default; and `resolved` finds what was made through an alias, so a `withShutdown` hook that asks for it by the interface closes it.
- `Container.extend` of a singleton that is a `Future` holds when that future fails: it is built again for the next request, and was then used without the decorator.
- `dartisan down` while the application is down already, or on a server that reads the file at that moment, no longer lets requests see it without its options: the `down` file is written beside its place and moved there, where a reader could find it empty and answer `503` on the paths of `--except` and to a visitor with the bypass cookie, and a full disk left it empty. It keeps the permissions that it had, and where another program holds it open on Windows, `down` fails and says so, and the old options stay. Two `dartisan up` at once are no error any more.
- `.idempotent()`: a request that lost its lock (its isolate stood still) and stores its answer late no longer replaces the answer of the request that ran meanwhile, when an older entry of the key ended just then.
- `EmbeddedWorkers.send` to a worker that is killed before it could take messages returns, where its caller waited for ever.
- `.env.encrypted` is decrypted with `LARAVEL_ENV_ENCRYPTION_KEY` also when `DARAVEL_ENV_ENCRYPTION_KEY` is there and empty, as a deployment leaves a secret that is not set: the file was passed over without a word.
- `DaravelUri.withQueryIfMissing` with a dotted key (`filter.status`) leaves a value that the query has there (`filter[status]=open`), as Laravel does; it replaced it.
- A `withSupervisorHook` that has not returned when the server stops no longer keeps `serveWith` from ending, with the application, the embedded workers and the coordinator still open behind it: a warning names it, and what it returns later is called at once.
- `withJobs` called a second time no longer drops the `configure` of the first call, and with it the queued listeners that were registered there: their jobs failed as unknown.
- `Container.tryMake` no longer hides a mistake in a registration: a service of the application whose factory asks for a type that is not registered counted as not registered itself, and the framework went on with its default (the DNS resolver of the `email:dns` rule, the translations) without a word.
- A second `withEvents`, `withSchedule` or `withRateLimits` no longer drops what the first one registered, without a word. Who added `.withEvents(paymentListeners)`, as the payments guide shows, to a new project, which has `.withEvents(registerListeners)` already, lost every other listener of the application.
