### Added

- `PrioritizedMiddleware` (with `MiddlewarePriority`) and `RunsAfterBindings`: a middleware of your own takes the place that Laravel's `$middlewarePriority` gives `EncryptCookies`, `StartSession`, `AuthenticatesRequests`, `ThrottleRequests` or `AuthenticatesSessions`, or runs after the route bindings as `can` does.
- `PreventRequestsDuringMaintenance.using(readTimeout:)`: how long one read of the store of the maintenance state may take, five seconds by default.
- `ExceptionHandler.reportTimeout`: how long an error answer waits for the reporters registered with `report`, all together, three seconds by default.

### Changed

- `dartisan route:list` (also `--json`) and `RouteEntry.activeMiddlewareEntries` and `runningMiddlewareEntries` give the middleware in the order that they run, no longer in the order they were written; a middleware group whose members do not run in a row is written out as its members.

### Upgrade notes

- The middleware of a route run in the order of Laravel's `$middlewarePriority`, however the route and its groups write them: cookies, session, `auth`, `throttle`, `auth.session`, the route bindings, `can`; what the list does not name stays where it was written. Three answers change. With `can` written before `throttle`, a request that the policy refuses now counts against the limit, and gets the 429 once it is used up. With `throttle` written before `auth` (also a `throttle` of a group around the route), a guest gets the 401 before the throttle counts, so give a limit that is to count guests' attempts a route without `auth`, as the login has. And an ability that `can` asked before a middleware that runs ahead of the bindings got the text of the path; it gets the model. To keep an order of your own, name the types in `m.priority([...])`.
- The start fails when `m.priority([...])` puts `can` (or another `RunsAfterBindings`) before the middleware that the route bindings follow, on a route whose bound parameter it reads: that `can` got the id instead of the model and answered 403 to everybody. The message names the route and the two types; list them the other way round.
- `PrioritizedMiddleware`, `MiddlewarePriority` and `RunsAfterBindings` are new public names of `package:daravel/daravel.dart`.
- A reporter registered with `exceptions.report` that throws no longer changes the answer: it is logged as an error (once a second) and the reporters after it are told. An error answer waits three seconds for its reporters at most (`exceptions.reportTimeout`), and a report that takes longer goes on after the answer.
- Several limits of one named limiter that have the same key (or none) have a counter each. `RateLimiter.clear('orders:$id')` does not reach them: their keys end in `:attempts:<max>:decay:<milliseconds>`. Give each limit a key of its own with `by` when the application clears them. The counters that run during the upgrade start again.
- Of two routes whose paths differ only in the names of their parameters, the first one registered answers, also when an earlier route has the parameter of the second (`/items/{id}/edit`, then `/items/{slug}`, then `/items/{id}`). Where the later one answered until now, register it first or give the first one a constraint; `dartisan route:explain GET /items/42` shows which one answers.

### Fixed

- `Mw.can` written before `Mw.throttle`, or before another middleware that runs ahead of the route bindings, answered 403 to everybody: the policy got the id from the path instead of the model, and nothing said so. The order in which a route writes them no longer matters.
- With the maintenance state in a store (`PreventRequestsDuringMaintenance.using`), a store that accepted the question and never answered kept every request of a freshly started server waiting for ever, and later froze the state it had read last. Such a read now counts as failed after five seconds: 503 while the state is not known yet, the health routes stay open, else the last known state, and the next check reads again.
- An exception reporter that hung (a monitoring service that does not answer) kept every error answer back for ever, also the 503 of a route timeout, and one that threw took the place of the error, so that a 404 failed as well.
- When the `render()` of an exception threw, it was called a second time for the same error, with everything it does beside the page.
- `ProcessRateLimitStore` with `blockedCacheTtl: Duration.zero` (or a `leaseTtl` of nothing) asked the coordinator without end once a limit was used up, and the request hung. A refusal remembered for one limit is no longer given to an attempt with another limit on the same key.
- A named limiter with several limits for the same key, such as `[Limit.perMinute(2).by(id), Limit.perHour(10).by(id)]`, counted every request once for each of them in one counter, so half of the allowed requests got a 429, and the hour ended with the minute. Each limit counts by itself now, as in Laravel.
- With several isolates, `RateLimiter.attempts`, `remaining`, `tooManyAttempts` and `availableIn` counted the hits that the worker had only reserved as attempts, and told an application that a limit was used up while its next attempt would have passed.
- Which of two matching routes answered could change with an unrelated route: a route went ahead of one registered before it when some earlier route had a parameter of the same name in that place.
- `cache.headers` dropped every `Cache-Control` line of an answer but the first: an answer with `max-age=60` and, on a second line, `no-store` was sent as `max-age=60, private`.
- A `206` with a compressible type was compressed and kept its `Content-Range`, so a client that joins the parts of a download got a broken file. It is sent as it is.
- `Accept-Encoding: *, gzip;q=0` was answered with gzip, which the client refuses there, and `*;q=0, gzip` without: what the header says of gzip goes before `*`, wherever it stands.
- A `JsonApiResource` that was written out before it was returned (a log line with `toJson()`, `toPayload()`) answered without the relationships that `?include=` asks for, and one used for a second request had those of the first.
