### Added

- `Request.fullUrl`, `fullUrlWithQuery` and `fullUrlWithoutQuery`, as Laravel's: the URL with the query string, built from the forwarded scheme, host and port like `url`; `fullUrl` keeps the query as the client sent it (#328).
- `TRUSTED_PROXIES` (addresses and CIDR ranges, or `*`) and `TRUSTED_HEADERS` (`for`, `proto`, `host`, `port`, `aws-elb`) mount `TrustProxiesMiddleware` first in the global stack, after metrics and before maintenance mode; a bad value stops the boot with a `ConfigException`. `MiddlewareRegistry.trustProxies(at:, headers:)` does the same in code, as Laravel's `$middleware->trustProxies()`, and wins over the environment (#328).
- `TrustProxiesMiddleware.fromConfig`, `parseProxies`, `allHeaders` and `awsElbHeaders` (#328).

### Upgrade notes

- An application that already reads `TRUSTED_PROXIES` itself and builds its own `TrustProxiesMiddleware` keeps working: one mounted in the global stack is used instead of the framework's. One mounted elsewhere (in a group, or built lazily by a wrapper) now runs after the framework's, which applies the same headers again (#328).
