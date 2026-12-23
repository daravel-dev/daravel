### Changed

- A signed URL holds for the route it was made for. One of a route with a domain verifies on that host only, and a path that begins with `//` is neither signed nor accepted on a route without a domain: `UrlSigner.sign` throws an `ArgumentError`, and `signed` answers `403`. What is signed for every other URL did not change, so links already sent keep working, also while servers of both versions run.
- `router.url()`, `routeUrl()` and the `Routes.*` builders leave out the empty segments of a wildcard's value: `/a//b` for `/files/{path*}` gives `/files/a/b`, and no path begins with `//`. The route receives the same value as before.
- `UrlSigner.sign` refuses a path with a `#fragment` with an `ArgumentError`. Such a URL never verified, because a browser does not send the fragment: add it to the signed URL.
- `router.fallback()` in a group with a `domain` answers on the hosts of that domain only, as in Laravel, with the parameters of the host. An application can have one per domain and one without, which answers on every other host.

### Upgrade notes

- Breaking: a signed link to a path that begins with `//`, which `signedUrl` made for a wildcard at the root (`/{path*}`) given a value that begins with `/`, no longer verifies. Make it anew: its path now begins with one slash.
- Breaking: `router.url()`, `router.signedUrl()`, `routeUrl()` and the `Routes.*` builders throw an `ArgumentError` for a parameter of a domain (`{tenant}.example.com`) that the route does not answer. Refused are a value with any character but letters, digits, `-` and `_` (so also one with a dot, such as `eu.acme`, and an international name, which goes in as `xn--…`), an empty one, one of more than 63 characters, and one that the `where` of the parameter does not allow. A port is accepted at the end of the domain only (`localhost:8000` for `{host}`). No request with such a host reached the route before either. `git grep -nE "domain[:(]"` finds the routes; check where the values come from before you build a page of links with them.
- Breaking: `router.url()`, `router.signedUrl()`, `routeUrl()` and the `Routes.*` builders throw an `ArgumentError` for a required parameter that is an empty text, as for a missing one and as Laravel does. Before, `/users/{user}` gave `/users/`, which is another route. An application that built the start of an address this way, or the root of a tree with `path: ''`, names the route without the parameter instead. A parameter that is `.` or `..`, or a wildcard's value with such a segment, is an `ArgumentError` too: a browser turns it into another path before it sends the request.
- Breaking: `router.signedUrl(query: ...)` throws an `ArgumentError` when the query holds `signature` or `expires`, as Laravel does. `signature` made a link that never verified; for a link that ends, use `expires:`.
- Breaking: a `router.fallback()` in a group with a `domain` no longer answers on other hosts, which get the `404` or go to the upstream of `withUpstream`. Register it outside of the group too when it should answer everywhere, for example for a health check by IP address.

### Fixed

- A route whose domain has a parameter does not match a request whose host is an IPv6 address. `fe80::1` was read as the host `fe80`. A domain with several parameters in one label (`{app}-{team}.example.com`) no longer matches a label of more than 63 characters, which DNS does not have.
- Route model binding looks a parameter with a default value (`.defaults({...})`) up after those that stand before it in the path, so `scopeBindings()` and a custom column (`{post:slug?}`) apply to it, whether the request gives it or not. It was looked up first, on its own.
- An integer primary key in a URL is read as any other integer column is: `/posts/0x10` is a `404` and no longer post 16. A number too large for an `integer` key on PostgreSQL is a `404` too, not a `500`.
