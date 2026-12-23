### Changed

- A signed URL holds for the route it was made for. One of a route with a domain verifies on that host only, and a path that begins with `//` is neither signed nor accepted on a route without a domain: `UrlSigner.sign` throws an `ArgumentError`, and `signed` answers `403`. What is signed for every other URL did not change, so links already sent keep working, also while servers of both versions run.

### Upgrade notes

- Breaking: a signed link to a path that begins with `//`, which `signedUrl` made for a wildcard at the root (`/{path*}`) given a value that begins with `/`, no longer verifies. Make it anew: its path now begins with one slash.
- Breaking: `router.url()`, `router.signedUrl()`, `routeUrl()` and the `Routes.*` builders throw an `ArgumentError` for a parameter of a domain (`{tenant}.example.com`) that the route does not answer. Refused are a value with any character but letters, digits, `-` and `_` (so also one with a dot, such as `eu.acme`, and an international name, which goes in as `xn--…`), an empty one, one of more than 63 characters, and one that the `where` of the parameter does not allow. A port is accepted at the end of the domain only (`localhost:8000` for `{host}`). No request with such a host reached the route before either. `git grep -nE "domain[:(]"` finds the routes; check where the values come from before you build a page of links with them.
