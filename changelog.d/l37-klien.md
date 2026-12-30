### Fixed

- HTTP client: with `retry()`, a request that was answered is no longer sent again because the disk of `sink()` failed with a `ConnectionException` of its own, as one behind S3 does; a `POST` that had charged a card charged it once more. The error of the disk comes out as it is.
- HTTP client: `timeout()` and a cancel also end a wait for the length of an attached file (a file system that does not answer); before, such an upload could wait for ever, held its place in `breaker(maxConcurrent:)`, and the request got its full time again after it. It is no failure of the service for the breaker.
- HTTP client: a chain of redirects that gives the same relative address (`../`) from two places is followed; it failed with "Redirect loop detected".
- HTTP client: an answer that is longer than `maxResponseSize()` counts for `breaker()` by its status; a service whose error pages were too long never opened it, and was called each time.
