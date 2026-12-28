### Changed

- Routing: a parameter whose constraint allows a slash takes several segments of the path, as in Laravel: `where('any', '.*')`, `whereIn('page', ['docs/start'])` and a router-wide `pattern` alike, with fixed text or parameters after it too, and `/{any}` with `.*` answers `/`. Such a parameter took one segment, so the catch-all route of a single page application answered 404 below its first level. Its value has the empty segments of the path too (`ab//cd==`). Where several parameters of a route allow a slash, the first for which the constraints hold takes them. `router.url` keeps the slashes of such a value (`/app/a/b`, not `/app/a%2Fb`) where the route answers that path with the same values; where it does not, or the value has an empty, `.` or `..` segment (a token of base64 with `//`, an address), they stay escaped, as before, and the value comes back as it was.
- `router.url` and `router.has` find a route by its name in an index: a URL took longer the more routes there are (about 2 ms for the last of 20,000).

### Upgrade notes

- A route whose constraint allows a slash (`.*`, `.+`, `[^.]+`, `\S+`) now answers deeper paths, and `/` for `/{any}`, that no route answered: they were a 404, a 405 (the path of a `POST` route), the fallback route's, forwarded (`withUpstream`), or, for an `any` route, an `OPTIONS` request that Daravel answered itself. What another route answered, `{path*}` included, or a file of `withStatic`, stays with it. To keep one segment, leave the slash out of the pattern: `[^/]+`.
- Breaking: a route whose path has a parameter beside fixed text or another parameter in one segment (`/files/{name}.{ext}`, `/@{user}`) is an `ArgumentError` when it is registered. It was registered as fixed text with braces (`/@{user}`), or as one parameter for the whole segment under a name like `name}.{ext`, so `routeParams['name']` was never there. Take the whole segment as one parameter, `/files/{file}` with `where('file', ...)`, and divide the value in the handler.

### Fixed

- A `HEAD` request goes to the route that answers `GET` for its path, as in Laravel. For a route of `router.match(['GET', …])` or `router.ws` it went to an `any` route instead, where one takes the path too, such as a catch-all. A route for `HEAD` without `GET` on the same path goes first, whichever of the two was registered first; behind a `router.get` it was never reached.
