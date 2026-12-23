### Fixed

- `Http.head(url)`, with a sink too, and an answer of `304` no longer throw `ResponseTooLargeException` when the `Content-Length` header is above `maxResponseSize`: it tells the size a `GET` would give, and no body follows.
