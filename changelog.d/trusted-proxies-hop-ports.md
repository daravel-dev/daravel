### Fixed

- `TrustProxiesMiddleware` reads each hop of `X-Forwarded-For` as Symfony 7.4's `Request::getClientIps()` does: `:port` comes off an IPv4 hop (`203.0.113.7:50001`) and `[...]` with its `:port` off an IPv6 one (`[2001:db8::7]:443`), and a hop that is not an address is dropped; only what PHP's `trim()` takes off is taken off a hop. Before, such a hop was never a trusted proxy and became `request.ip`, so a gateway that appends the client's port (Azure Application Gateway) gave each connection its own `request.ip`, and with it its own per-IP rate limit.

### Upgrade notes

- `request.ip` behind a trusted proxy can change: a hop with a port is the address without it, a hop that is not an address (`unknown`, `_hidden`, `unix:`) is no longer the client and hides the hops on its left (the client is then the rightmost untrusted address on its right, or else the first trusted hop after it, or the peer), and `request.ips` lists only the hops that are addresses, without their ports.
- `DaravelUri.withQuery` (and `request.fullUrlWithQuery` / `fullUrlWithoutQuery`) now escapes `!`, `*`, `'`, `(` and `)` in the query, as PHP's `rawurlencode`: code that compares such a URL with a string written by hand needs the escapes (`%21`, `%2A`, `%27`, `%28`, `%29`).
