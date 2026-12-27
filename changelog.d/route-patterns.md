### Changed

- Routing: a parameter whose constraint allows a slash takes several segments of the path, as in Laravel: `where('any', '.*')`, `whereIn('page', ['docs/start'])` and a router-wide `pattern` alike, with fixed text or parameters after it too, and `/{any}` with `.*` answers `/`. It took one segment, so the catch-all route of a single page application answered 404 below its first level. `router.url` keeps the slashes of such a value (`/app/a/b`, not `/app/a%2Fb`).

### Upgrade notes

- A route whose constraint allows a slash (`.*`, `.+`, `[^.]+`, `\S+`) now answers deeper paths, and `/` for `/{any}`, which were a 404 or the fallback route's. A route with a more specific path still goes before it. To keep one segment, leave the slash out of the pattern: `[^/]+`.
