### Fixed

- A WebSocket on which the client sent a PING while the close frame of the server was on its way out no longer logs `Uncaught error in the server's zone: Bad state: Cannot add event after closing`, and what the client sent behind the PING is still read.
- `a[05]=x`, `a[+5]=x` and other keys that are no number as PHP writes one no longer count for the next `a[]`, in a query, a form and `parseQueryString`: it is `0`, as in PHP. Behind `a[9223372036854775807]` nothing is appended any more, where the next keys were negative.
- A request body that was refused, or that could not be read or parsed, is no longer an empty one for whoever asks for it next: malformed JSON or a multipart form that is cut off, caught by a middleware, was no input at all to the route behind it. Two reads at the same moment (`Future.wait` over two `request.input()`) both get the body, where the second got an empty one. A body refused for its declared `Content-Length` can be read once `maxBodyBytes` allows it.
- A request whose `bodyStream()` was cancelled no longer counts as refused when its time runs out afterwards, which closed a connection that could be used again.
- `SESSION_SAME_SITE` is read as Laravel reads it: `Lax` and `Strict` in any case, and `(null)` or `NULL` for a cookie without the attribute. The application did not start with them.
- Sessions: a page that does not ask for the user keeps the session of a visitor with a remember cookie (`SESSION_DRIVER=database`). Storing it signed them in halfway, so what the session held was lost, or the cookie named a session that was not stored.
- Two that use the input of a request at once no longer get in each other's way: two `request.merge()` keep the fields of both, `replace()` while a form is still read stays, and an input transformer runs once for all who ask while the body arrives.
- `request.inputSync()` sees what `merge()` or `replace()` put into the body, where it gave the value of the query string until the next `all()`.
- `request.input('items.01')` is no longer the second item of a list: `01` is another key, as `has()` and PHP have it.
- A multipart form that is in memory already and was refused for `maxBodyBytes` is read once the limit is higher; `enforceLimitOnBodyRead()` still counts what a stream gave away after `bytes()` was asked for; and a body that somebody else listens to is an error for who reads it, where `body()` and `bodyStream()` waited for ever.

### Upgrade notes

- A request whose `Transfer-Encoding` holds a control character or a no-break space beside `chunked` (`chunked\x0b`) is refused with 400 and its connection closed. It was read as `chunked`; HTTP has only the space and the tab as white space there (RFC 9110 §5.6.3).
- `request.body()`, `all()` and `input()` throw the same error again when the body of the request was refused, or could not be read or parsed before, and `bytes()` and `bodyStream()` when it was refused or could not be read. An application that catches the error of a first read and goes on without the body gives `body()`, `all()` and `input()` one with `request.replace({})`. One that answers a form with a `ValidationException` of its own for such a body does so too, before it throws: the redirect back to the form keeps the input in the session, and asking for it gives the same error, so the visitor gets the bare 400 or 413 and no form.
