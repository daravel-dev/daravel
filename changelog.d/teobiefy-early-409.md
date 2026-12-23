### Upgrade notes

- Breaking: `daravel_teobiefy`: a request without a body, or with one that is a JSON list or a text, that sends an `X-Session-Id` the store does not know (expired, malformed, another server) is answered `409 SESSION_KEY_REQUIRED` before its handler, on a route behind `teobiefy` and for any method but `GET`, `HEAD` and `OPTIONS`. So is one whose answer has nothing to encrypt (`204 No Content`, a text, JSON without `data`), which was served before. A client that shakes hands on a `409`, the same byte for byte, and repeats the request needs no change. To serve a route without that, let `encryptResponse` return false for it or use `withoutMiddleware(const ['teobiefy'])`. A client that sends no session id is answered as before.
- Breaking: `daravel_teobiefy`: `encryptResponse` is asked before the handler as well for such a request, and true is the `409`: decide on the route (`Teobiefy.routeIs`), not on what the handler sets. After false or an exception the handler runs and the function is asked again, as before.

### Fixed

- `daravel_teobiefy`: a write without a body (a `DELETE`, a "send the mail again" button) from a client whose session had expired ran its handler and was answered `409 SESSION_KEY_REQUIRED` afterwards. The client shook hands and repeated it, as it should, and the work was done twice. A client that sends no session id can still meet this when it shakes hands only after its first write; the guide says how to avoid it.
