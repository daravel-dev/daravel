### Fixed

- `dart:io`: a client that sent all of its request, closed its sending side and read on got only a part of an answer that did not wait for the body (a `401`, a `404`, a handler that ignores the body): of 32 MB it got 9. The answer is sent whole now, within the second such a connection is kept for.
- `dart:io`: when writing such an answer failed at once, its connection stayed open until the client closed it. It is closed now.
- `dart:io`: a stop waits until an answer that did not wait for the body of its request (a `401`, a `404`, a handler that ignores the body) is written, as it does for any other, up to the second such a connection is kept for. When it was the last thing the server did, the process ended with it on its way: of an answer of 32 MB the client got 11.
