### Added

- With `APP_DEBUG=true` a request no route answers is told what would have worked (#441). A 404 names the nearest routes (a mistyped segment, a forgotten `/api`, another domain, a constraint the path does not meet), and a 405 the methods and the routes that have them: on the error page for a browser, as `solutions` beside `message` in JSON. A renderer of the application still comes first, a 404 thrown by a handler keeps its body, and without `APP_DEBUG` no route is searched for or named, nor ever with `APP_ENV=production` (also not with `APP_ALLOW_DEBUG_IN_PRODUCTION=true`).

### Upgrade notes

- With `APP_DEBUG=true` only: the 404 of an unknown path and the 405 of a wrong method have a `solutions` key in their JSON, and a browser (`Accept: text/html`) gets the error page with that status instead of the JSON. A test that compares the whole body of such an answer runs with `APP_DEBUG=false`, or compares `message` alone.
