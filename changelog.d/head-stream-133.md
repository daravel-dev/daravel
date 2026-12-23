### Fixed

- A `HEAD` request to a route that answers with a stream (a file, a download, an export) lets go of that stream: it is cancelled at once. Before, nobody ever read or cancelled it, so what it held, such as an open file or a connection to another server, stayed until the process ended. This is so for `Response.withoutBody()` itself, too: do not send the stream of the original after it.
