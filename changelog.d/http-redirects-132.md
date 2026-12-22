### Fixed

- An `Http` request that times out, or is cancelled, after it followed a redirect closes the connection it waits on. That connection stayed open and kept its place under `maxConnectionsPerHost`, and the one the redirect had come on was closed instead, even when another request was using it by then.

### Upgrade notes

- Breaking: `Http` follows redirects itself, by the rules `dart:io` has: at most five, those of a `GET`, a `HEAD` and the `303` of a `POST`, and no `Authorization` or `Cookie` to another origin. Nothing changes for a request. An `HttpClient` written by hand for `HttpClientFactory(clientFactory:)`, as in a test, must now have the setter `followRedirects` on its requests, which is always set to `false`, and `isRedirect` on its responses: without them every request fails with a `NoSuchMethodError`. One that followed redirects itself answers with the last response as before, whose `isRedirect` is `false`.
