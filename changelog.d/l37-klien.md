### Fixed

- HTTP client: with `retry()`, a request that was answered is no longer sent again because the disk of `sink()` failed with a `ConnectionException` of its own, as one behind S3 does; a `POST` that had charged a card charged it once more. The error of the disk comes out as it is.
- HTTP client: `timeout()` and a cancel also end a wait for the length of an attached file (a file system that does not answer); before, such an upload could wait for ever, held its place in `breaker(maxConcurrent:)`, and the request got its full time again after it. It is no failure of the service for the breaker.
- HTTP client: a chain of redirects that gives the same relative address (`../`) from two places is followed; it failed with "Redirect loop detected".
- HTTP client: an answer that is longer than `maxResponseSize()` counts for `breaker()` by its status; a service whose error pages were too long never opened it, and was called each time.
- HTTP client: a faked answer keeps to the request's `timeout()`, its cancel and its `maxResponseSize()`. One stubbed with a stream that does not end made the test wait for ever, as did such an attachment, and a stub that is no stream was never too large; now a test sees what production does.
- `deleteFileAfterSend` deletes the file it has sent, and no longer one that took its place meanwhile (another request that made the same report again): that one was gone before anybody had it. A file replaced before its sending began ends the response with an error, where the first bytes of the new one went out under the length of the old.
- Files and downloads: `If-None-Match` and `If-Range` are compared with the `ETag` that the client was given, also when the application set its own in `headers`: it was never a 304, and its download never resumed. A weak one does not resume a download.
- Files and downloads: `If-Range` with a date gives the whole file. Two versions of one second have the same date, so a client that went on by it could join halves of both. Every file response has an `ETag`, which a client that resumes has to send where there is one.
- `withUpstream`: Laravel gets the `Accept-Encoding` and the `User-Agent` of the client, or none when it sent none. Those of `dart:io` went out before each, so a client that had asked for no compression could get `gzip`, and Laravel saw (and logged) two user agents.
- `withUpstream`: a request whose time is up just as the connection to Laravel opens is not sent any more. It was sent after the client had its 504, on a connection already given up, whose error nobody took.
- `dartisan static:hash` and `StaticFiles.writeManifest` read each file again, as they say. After a scan in the same process, a file changed with its size and time kept (a deployment that keeps times) kept its old version, under which browsers hold the old file for a year.
- Uploads: the client name of a file sent as `C:\fakepath\name.png` is `name.png`; it was `C:fakepathname.png`. In the header of a part a backslash escapes a quote and a backslash only, as in PHP.
- `ShadowCompare.bytes` with `shadowNormalizeKeys`: outside of the named values every byte is compared. The JSON was decoded and written again, so two large numbers that are one `double` were equal, and so were other spaces and escapes.
- `withUpstream`: a request with a header that holds bytes past ASCII reaches Laravel, each such byte as `%XX` (`dart:io` sends no others). It was answered 500: a visitor whose cookie a script had set to `José`, or whose city a proxy in front had added as `São Paulo`, saw no page of the Laravel application.
- HTTP client: `asForm()` sends a `json:` map as Laravel does, with `http_build_query`: `items[0][price]=p_1` for lists and maps, `1` and `0` for booleans, and nothing for `null`. The other side got `[{price: p_1}]`, `true` and the text `null`.
- HTTP client: a JSON `Content-Type` that the caller has set (`application/vnd.api+json`) is sent with a `json:` body; it was replaced by `application/json`. `ClientRequest.isJson` knows such a type too, as in Laravel.
- HTTP client: an answer that is not compressed as its `Content-Encoding` says throws a `ConnectionException`, as in Laravel, which `retry()` and `breaker()` see; a `FormatException` of `dart:io` came out.
- HTTP client: an attached file that grows while it is sent, such as a log, goes out as long as it was at first. The upload failed with "Content size exceeds specified contentLength".

### Upgrade notes

- `Http.fake`: a stub longer than the request's `maxResponseSize()` (32 MiB without one) throws `ResponseTooLargeException`, and one whose stream does not end within the `timeout()` a `ConnectionException`, as a real answer does. A test that relied on the fake passing over these limits fails now.
- A download that goes on by date alone (`If-Range` with the `Last-Modified`, not the `ETag`) gets the whole file with 200 instead of the rest with 206.
- `ShadowCompare.bytes` with `shadowNormalizeKeys` can report differences in spaces, escapes and the spelling of numbers that it passed over before.
- `Http.asForm()` with a `json:` map: a boolean goes out as `1` or `0` and not as `true` or `false`, a `null` not at all, and a list or map as `key[0]=…` and `key[name]=…`, as from Laravel. Give a text (`'true'`) to a service that wants one.
