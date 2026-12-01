### Changed

- A method longer than 32 characters is held as its first 32 characters and `…` in the access line, in the error lines of the log and in the message of a `405` (`Request.methodText`).

### Fixed

- A response whose status has no body (1xx, 204, 304) is sent as its status and headers only, whatever body the response object holds and whatever the source of a streamed one does: no body, no `Content-Length` and no `Transfer-Encoding`, for a `GET` and for a `HEAD`. The source is let go of (listened to and cancelled at once, not waited for), so a file to delete once sent is deleted and the upstream connection of a proxied `304` is given back; the `Content-Length` an upstream put on its `304` is not passed on.
- A response to a request whose body was not read follows the rules of every other: a status without a body goes out without `Transfer-Encoding`, and a length declared for no content is a failed write.
- A request whose method on the wire is `HEAD` gets no body whatever the application made of the request (`Request.overrideMethod`): the source of a streamed body it was answered with is let go of instead of being read to its end.
- A negative length declared for no content (`Response(contentLengthOverride: …)`) declares none: the response goes out with `Content-Length: 0`, on both ways of writing.
