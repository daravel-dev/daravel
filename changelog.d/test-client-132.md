### Fixed

- `TestClient`: header names count in any case. A test's own `X-XSRF-TOKEN` or `X-CSRF-TOKEN` is sent instead of the token of the browser's cookie, its own `Cookie` is added to the browser's cookies, and of a header given twice (`Accept`, then `accept`) the last one is sent.
- `TestClient.browser()`: a second `withSession` adds its data to the session as the requests left it. It put the data of the first one back as well.

### Upgrade notes

- Breaking: `assertJsonStructure(structure, path)` fails when nothing is at `path` also for an empty structure (`[]` or `{}`), which passed.
