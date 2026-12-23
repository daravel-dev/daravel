### Fixed

- Daravel's own native core (experimental, `HTTP_NATIVE_BACKEND=core`): an answer in parts is no longer cut off for a client that reads it steadily while the application adds to it, or because the client goes on sending its request body meanwhile. A client that closes its sending side half way through its body gets the rest of an answer that had begun; the application gets an error on the body. A client that takes nothing of its answer is now dropped after `HTTP_NATIVE_SEND_TIMEOUT` even if it goes on sending. A client that is still sending its body when a short answer is ready gets all of that answer: its connection stays open while it sends, up to `HTTP_REQUEST_TIMEOUT`, instead of 2 seconds. With `HTTP_NATIVE_MAX_CONNECTIONS` reached, a stop takes in a client that waited for the place of a connection that has just ended, or on which all is said, and a shared server on port 0 no longer looks like that of another process.

### Upgrade notes

- With `HTTP_NATIVE_BACKEND=core`, parts of an answer no longer give the client more time for its request body. A client that pauses its upload for longer than `HTTP_REQUEST_TIMEOUT` (30 seconds) while it gets its answer now causes a `408` error on the body in the application. The answer goes on, unless the application makes it from that body: then it breaks off there. Raise that setting for clients that pause so long.
