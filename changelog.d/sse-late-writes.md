### Upgrade notes
- `Response.sse`: a client that is behind may have up to four times `maxBufferedBytes` waiting (4 MiB by default) for a moment, or for as long as it catches up; the stream ended at once past the limit itself. Set `maxBufferedBytes` lower where the memory of many such clients counts.

### Fixed
- `Response.sse`: several events sent at once, larger together than `maxBufferedBytes`, no longer end the stream of a client that reads because the server hears a moment later that a write has ended, as always on Windows. A client counts as slow when more than the limit waits and does not become less for a quarter of a second, and at once past four times the limit.
