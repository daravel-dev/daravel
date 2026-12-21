### Fixed

- A WebSocket connection whose client went away (or closed its side) before the server's own close had completed, as can happen on Windows when the server closes it for a violation, was kept open for the close grace, one second by default, after its session ended: nothing could arrive any more to end it sooner. The connection now ends with the session, as it already did when the client went away after the session ended.
