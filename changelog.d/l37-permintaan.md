### Fixed

- A WebSocket on which the client sent a PING while the close frame of the server was on its way out no longer logs `Uncaught error in the server's zone: Bad state: Cannot add event after closing`, and what the client sent behind the PING is still read.
