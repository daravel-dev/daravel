### Fixed

- HTTP client: with `retry()`, a request that was answered is no longer sent again because the disk of `sink()` failed with a `ConnectionException` of its own, as one behind S3 does; a `POST` that had charged a card charged it once more. The error of the disk comes out as it is.
- HTTP client: `timeout()` and a cancel also end a wait for the length of an attached file (a file system that does not answer); before, such an upload could wait for ever, held its place in `breaker(maxConcurrent:)`, and the request got its full time again after it. It is no failure of the service for the breaker.
- HTTP client: a chain of redirects that gives the same relative address (`../`) from two places is followed; it failed with "Redirect loop detected".
- HTTP client: an answer that is longer than `maxResponseSize()` counts for `breaker()` by its status; a service whose error pages were too long never opened it, and was called each time.
- HTTP client: a faked answer keeps to the request's `timeout()`, its cancel and its `maxResponseSize()`. One stubbed with a stream that does not end made the test wait for ever, as did such an attachment, and a stub that is no stream was never too large; now a test sees what production does.
- `deleteFileAfterSend` deletes the file it has sent, and no longer one that took its place meanwhile (another request that made the same report again): that one was gone before anybody had it. A file replaced before its sending began ends the response with an error, where the first bytes of the new one went out under the length of the old.

### Upgrade notes

- `Http.fake`: a stub longer than the request's `maxResponseSize()` (32 MiB without one) throws `ResponseTooLargeException`, and one whose stream does not end within the `timeout()` a `ConnectionException`, as a real answer does. A test that relied on the fake passing over these limits fails now.
