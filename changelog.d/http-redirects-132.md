### Fixed

- An `Http` request that times out, or is cancelled, after it followed a redirect closes the connection it waits on. That connection stayed open and kept its place under `maxConnectionsPerHost`, and the one the redirect had come on was closed instead, even when another request was using it by then.
- The `User-Agent` of an `Http` request is the one it was given (`Daravel` by default), not `Dart/3.14 (dart:io), Daravel`. An `Accept-Encoding` of the caller's own replaces the `gzip` of `dart:io` too, and the `Authorization` of `withToken` or `withBasicAuth` the login in a URL; both were sent before, in one header. After a redirect the caller's `User-Agent` and `Accept-Encoding` were lost, and now go along.
- A redirect to an address that cannot be used (malformed, without a host, or neither `http` nor `https`) is a `ConnectionException`, which `retry` and `breaker` count as a failure of the service. It was a `FormatException` or an `ArgumentError`, as if the caller's URL were wrong.

### Upgrade notes

- Breaking: `Http` follows redirects itself, by the rules `dart:io` has: at most five, those of a `GET`, a `HEAD` and the `303` of a `POST`, and no `Authorization` or `Cookie` to another origin. Which redirects are followed does not change. An `HttpClient` written by hand for `HttpClientFactory(clientFactory:)`, as in a test, must now have the setter `followRedirects` on its requests, which is always set to `false`, `set` on the headers of its requests, where `add` was enough, and `isRedirect` on its responses: without them every request fails with a `NoSuchMethodError`. One that followed redirects itself answers with the last response as before, whose `isRedirect` is `false`.
