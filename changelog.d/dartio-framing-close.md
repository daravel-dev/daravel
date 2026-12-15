### Changed

- On the default `dart:io` engine, a request with ambiguous framing (`Transfer-Encoding: chunked` together with `Content-Length`, or `chunked` named more than once) is now refused with `400` (`{"message":"Malformed request framing."}`) before load shedding, middleware or a route sees it, and its connection is closed, as RFC 9112 §6.1 allows. As `dart:io` does not always expose `Content-Length` when `Transfer-Encoding` is present, the engine now reads the request heads of each connection from its bytes. A transfer coding that does not end in `chunked`, and a `Content-Length` that is not plain digits or comes twice, are refused by `dart:io`, which closes the connection without a response, as before; nothing of the connection after the byte `dart:io` fails on, or after the head it refuses, is handed on to it.

### Upgrade notes

- A client that sends `Transfer-Encoding: chunked` together with `Content-Length`, or names `chunked` twice, now gets `400` and a closed connection where its request was served before.
