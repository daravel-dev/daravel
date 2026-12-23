### Fixed

- A handler that answers with a status below 200 (`Response(status: 103)`) no longer sends it: such a status ends no request, so the client waited on, and took the answer to its next request on the connection for the answer to this one. The client gets a `500`, and the log says which status it was. The `101` of a WebSocket route is not touched.

### Upgrade notes

- Breaking: `Response(status: ...)` with a status below 200 as the answer of a handler is answered `500` and logged as an error, on every HTTP engine. Answer with a status from 200 on.
