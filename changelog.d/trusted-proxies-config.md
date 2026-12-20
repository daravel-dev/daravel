### Added

- `Request.fullUrl`, `fullUrlWithQuery` and `fullUrlWithoutQuery`, as Laravel's: the URL with the query string, built from the forwarded scheme, host and port like `url`; `fullUrl` keeps the query as the client sent it (#328).
- `TRUSTED_PROXIES` (addresses and CIDR ranges, or `*`) and `TRUSTED_HEADERS` (`for`, `proto`, `host`, `port`, `aws-elb`) mount `TrustProxiesMiddleware` first in the global stack, after metrics and before maintenance mode; a bad value stops the boot with a `ConfigException`. `MiddlewareRegistry.trustProxies(at:, headers:)` does the same in code, as Laravel's `$middleware->trustProxies()`, and wins over the environment (#328).
- `TrustProxiesMiddleware.fromConfig`, `parseProxies`, `allHeaders` and `awsElbHeaders` (#328).

### Changed

- With `trustAll` (`TRUSTED_PROXIES=*`), `TrustProxiesMiddleware` trusts only the immediate peer as a hop of `X-Forwarded-For`, as Laravel does: `request.ip` is the rightmost address there that is not the peer, and the leftmost only when every one is (#328).

### Fixed

- An IPv4-mapped IPv6 peer or hop (`::ffff:10.0.0.1`, how a dual-stack socket shows an IPv4 client) matches IPv4 ranges in `Cidr` and `TrustProxiesMiddleware`, and a `::ffff:0:0/96` range holds IPv4 addresses (#328).

### Upgrade notes

- An application that already reads `TRUSTED_PROXIES` itself and builds its own `TrustProxiesMiddleware` keeps working: one mounted in the global stack is used instead of the framework's. One mounted elsewhere (in a group, or built lazily by a wrapper) now runs after the framework's, which applies the same headers again (#328).
- Behind more than one proxy with `*`, `request.ip` is now the address the proxy next to the application received the request from; list every proxy's range in `TRUSTED_PROXIES` instead of `*` to get the client's address (#328).
