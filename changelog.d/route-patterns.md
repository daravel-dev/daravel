### Changed

- Routing: a parameter whose constraint allows a slash takes several segments of the path, as in Laravel: `where('any', '.*')`, `whereIn('page', ['docs/start'])` and a router-wide `pattern` alike, with fixed text or parameters after it too, and `/{any}` with `.*` answers `/`. It took one segment, so the catch-all route of a single page application answered 404 below its first level. `router.url` keeps the slashes of such a value (`/app/a/b`, not `/app/a%2Fb`).
- `router.url` and `router.has` find a route by its name in an index: a URL took longer the more routes there are (about 2 ms for the last of 20,000).

### Upgrade notes

- A route whose constraint allows a slash (`.*`, `.+`, `[^.]+`, `\S+`) now answers deeper paths, and `/` for `/{any}`, which were a 404 or the fallback route's. A route with a more specific path still goes before it. To keep one segment, leave the slash out of the pattern: `[^/]+`.
- Breaking: a route whose path has a parameter beside fixed text or another parameter in one segment (`/files/{name}.{ext}`, `/@{user}`) is an `ArgumentError` when it is registered. It was registered as fixed text with braces (`/@{user}`), or as one parameter for the whole segment under a name like `name}.{ext`, so `routeParams['name']` was never there. Take the whole segment as one parameter, `/files/{file}` with `where('file', ...)`, and divide the value in the handler.
