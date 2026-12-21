### Fixed

- A WebSocket `close()` with frames still queued drops them only once the client took none for 5 s, counted again from each frame it takes, and 30 s after the close at most. It used to drop them 5 s after the close, so a client that read late but steadily behind small socket buffers (macOS) lost what was queued (#808).
