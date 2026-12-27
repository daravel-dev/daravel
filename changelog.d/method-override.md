### Changed

- A `_method` or `X-HTTP-Method-Override` that no route has (`FOO`, `PURGE`) is answered with a 405, and one that is no word (`P-T`) with a 400, as in Laravel. Both were ignored, and the `POST` route ran. `GET`, `HEAD`, `OPTIONS`, `CONNECT` and `TRACE` are still ignored, and a form is still read for its `_method` only where the path has a `PUT`, `PATCH` or `DELETE` route.

### Upgrade notes

- A `POST` whose `X-HTTP-Method-Override` header, or `_method` in the query or in a form that is read, holds something other than `PUT`, `PATCH`, `DELETE` or one of the ignored methods no longer runs the `POST` route: it is a 405 or a 400. An empty value is still ignored.
