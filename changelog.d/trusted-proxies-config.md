### Added

- `Request.fullUrl`, `fullUrlWithQuery` and `fullUrlWithoutQuery`, as Laravel's: the URL with the query string, built from the forwarded scheme, host and port like `url`; `fullUrl` keeps the query in the order the client sent it, and `fullUrlWithoutQuery` removes a top-level key that is the name first and reaches into lists by index (`users.0.token`), as `Arr::forget` (#328).
- `TRUSTED_PROXIES` (addresses and CIDR ranges, or `*`) and `TRUSTED_HEADERS` (`for`, `proto`, `host`, `port`, `aws-elb`) mount `TrustProxiesMiddleware` first in the global stack, after metrics and before maintenance mode; a bad value stops the boot with a `ConfigException`. `MiddlewareRegistry.trustProxies(at:, headers:)` does the same in code, as Laravel's `$middleware->trustProxies()`, and wins over the environment; it takes any list of strings, an untyped `[]` included (#328).
- `TrustProxiesMiddleware.fromConfig`, `parseProxies`, `allHeaders` and `awsElbHeaders` (#328).

### Changed

- With `trustAll` (`TRUSTED_PROXIES=*`), `TrustProxiesMiddleware` trusts only the immediate peer as a hop of `X-Forwarded-For`, as Laravel does: `request.ip` is the rightmost address there that is not the peer, and the leftmost only when every one is (#328).

### Fixed

- An IPv4-mapped IPv6 peer or hop (`::ffff:10.0.0.1`, how a dual-stack socket shows an IPv4 client) matches IPv4 ranges in `Cidr` and `TrustProxiesMiddleware`, and a `::ffff:0:0/96` range holds IPv4 addresses (#328).
- `DaravelUri.withQuery` encodes the query as PHP's `rawurlencode`, as `http_build_query(..., PHP_QUERY_RFC3986)` does: `!`, `*`, `'`, `(` and `)` are now escaped (#328).
- `Cidr.parse` takes a prefix of decimal digits only: `10.0.0.0/-0`, `/+8` and `/0x0` were read as numbers, and `/-0` trusted every IPv4 peer (#328).

### Upgrade notes

- An application that already reads `TRUSTED_PROXIES` itself and builds its own `TrustProxiesMiddleware` keeps working: one mounted in the global stack, by `withMiddleware`, by a service provider when it boots, or after the first request, is used instead of the framework's. One mounted elsewhere (in a group, or built lazily by a wrapper) now runs after the framework's, which applies the same headers again (#328).
- Behind more than one proxy with `*`, `request.ip` is now the address the proxy next to the application received the request from; list every proxy's range in `TRUSTED_PROXIES` instead of `*` to get the client's address (#328).
