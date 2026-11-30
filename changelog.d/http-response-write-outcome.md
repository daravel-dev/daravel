### Changed

- The method of a request decides whether its response has a body as the socket does: only a request line that says exactly `HEAD` is a `HEAD` request, answered with the headers of the `GET` and no body. Any other spelling of it (`head`, `Head`) is a `GET`: routed and answered as one, with its body, and `Request.method` and `Request.originalMethod` say `GET`; other methods are upper-cased as `get` is. A request that only `Request.overrideMethod` makes a `HEAD` keeps its body.

### Fixed

- A response that cannot be written whole (a stream that does not match its declared length, a source that fails, a response that cannot be ended) is a failed write of its request: logged once as `Failed to write response` with the type of the error and the first line of its text (200 characters at most, without what `dart:io` quotes of the response in it and without a URL), counted in `ServerEngine.writeFailures` and `http_response_write_failures_total{worker}`, its request terminated as any other, and its connection closed.
