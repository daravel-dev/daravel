### Fixed

- A `304` of the `cache.headers` middleware inside `CompressResponseMiddleware` carries the `ETag` and the `Vary` that the `200` to the same request would (RFC 9110 §15.4.5): the weak `W/"x"` and `Accept-Encoding`. It had the strong `"x"` and no `Vary`, and a cache must not refresh the response it holds under a weak tag from a `304` with a strong one (#1027).
