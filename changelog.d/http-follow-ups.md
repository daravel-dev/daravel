### Added

- `http_responses_uncompressed_total{reason}` on `/metrics` counts the bodies of 1 MiB or more that `CompressResponseMiddleware` left uncompressed because no worker isolate was free: `wait` when none came free within `HTTP_COMPRESS_OFFLOAD_WAIT`, `queue_full` when `Concurrency.maxQueue` refused the body. Nothing showed the extra bytes sent under overload (#1028).

### Upgrade notes

- Breaking: `dartisan route:explain` exits with 2 when the application does not boot, or fails while it explains; it exited with 1, as for a request that no route answers, so a tool that reads the file of `--output` could not tell a new report from an older one. A script that takes 1 for a failed boot has to look for 2 (#1028).
- New public names: `AppMetrics.uncompressed` and `AppMetrics.recordUncompressed` (#1028).

### Fixed

- A `304` of the `cache.headers` middleware inside `CompressResponseMiddleware` carries the `ETag` and the `Vary` that the `200` to the same request would (RFC 9110 §15.4.5): the weak `W/"x"` and `Accept-Encoding`. It had the strong `"x"` and no `Vary`, and a cache must not refresh the response it holds under a weak tag from a `304` with a strong one (#1027).
