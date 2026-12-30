### Fixed

- A WebSocket on which the client sent a PING while the close frame of the server was on its way out no longer logs `Uncaught error in the server's zone: Bad state: Cannot add event after closing`, and what the client sent behind the PING is still read.
- `a[05]=x`, `a[+5]=x` and other keys that are no number as PHP writes one no longer count for the next `a[]`, in a query, a form and `parseQueryString`: it is `0`, as in PHP. Behind `a[9223372036854775807]` nothing is appended any more, where the next keys were negative.
