### Changed

- A signed URL holds for the route it was made for. One of a route with a domain verifies on that host only, and a path that begins with `//` is neither signed nor accepted on a route without a domain: `UrlSigner.sign` throws an `ArgumentError`, and `signed` answers `403`. What is signed for every other URL did not change, so links already sent keep working, also while servers of both versions run.

### Upgrade notes

- Breaking: a signed link to a path that begins with `//`, which `signedUrl` made for a wildcard at the root (`/{path*}`) given a value that begins with `/`, no longer verifies. Make it anew: its path now begins with one slash.
