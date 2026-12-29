### Changed

- A message of a WebSocket leaves the server in one write instead of two, on both engines, so usually in one packet when it fits in one. The header of a frame went out in a write of its own before the payload, which with `TCP_NODELAY` mostly made two packets of a message, however short. Messages whose frame is longer than 16 KiB are written as before, header and payload one after the other, so that a long payload is not copied.
