### Fixed

- `dart:io`: a stop waits until an answer that did not wait for the body of its request (a `401`, a `404`, a handler that ignores the body) is written, as it does for any other, up to the second such a connection is kept for. When it was the last thing the server did, the process ended with it on its way: of an answer of 32 MB the client got 11.
