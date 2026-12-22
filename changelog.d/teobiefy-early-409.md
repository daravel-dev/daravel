### Upgrade notes

- Breaking: Teobiefy: a `POST`, `PUT`, `PATCH`, `DELETE` or any other method than `GET`, `HEAD` and `OPTIONS` from a client whose session is missing, expired or unknown (and that the legacy key does not serve) is answered `409 SESSION_KEY_REQUIRED` before its handler on a route behind `teobiefy`, also without a body. The answer is the same, byte for byte, and a client that shakes hands on it and repeats the request needs no change. What changes is a route whose answer has nothing to encrypt (`204 No Content`, a text, JSON without `data`, so also a 401 or 422 of its own): it answered such a client and is a `409` now. If a client that never shakes hands calls it, let `encryptResponse` return false for the route, or leave the middleware out with `withoutMiddleware(const ['teobiefy'])`; the same goes for a handshake of your own that takes no body. The routes for which `encryptResponse` returns false, and `teobiefy` as global middleware, work as before; `teobiefy.aes` and the profiles have no sessions.
- Teobiefy: `encryptResponse` is asked before the handler as well for such a request. An exception it throws then is ignored, and it is asked again after the handler.

### Fixed

- Teobiefy: a write without a body (a `DELETE`, a "send the mail again" button) from a client whose session had expired ran its handler and was answered `409 SESSION_KEY_REQUIRED` afterwards. The client shook hands and repeated it, as it should, and the work was done twice.
