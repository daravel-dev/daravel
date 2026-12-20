### Added

- `Http.attach(name, contents)` and `PendingRequest.attach` send `multipart/form-data` uploads, as Laravel's `Http::attach()`: a `File`, bytes, a `String` or a `Stream<List<int>>`, streamed as the connection sends it, with an exact `Content-Length` when every length is known (else chunked); `form:` fields and `json:` map entries become text parts (#492).
- `Http.fake` records multipart parts in `ClientRequest.parts` (`ClientPart`), with `ClientRequest.hasFile(name, contents:, filename:)` and `isMultipart` for `assertSent`; `data()` gives the text fields (#492).
