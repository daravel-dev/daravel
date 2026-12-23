### Fixed

- Rate limits of 32 attempts or more, with several isolates: a limit holds across the end of its window. A worker could spend hits it had leased before the end in the window after it, where nobody counted them: up to 15 for each worker, for 200 ms at most. A lease now ends with its window, also when its answer comes later.
- `limiter.clear` and `limiter.flush` while the same worker waits for a lease of the key: the hits of that lease are no longer spent next to the new count, and hits that a worker gives back after a clear are no longer taken off the new count.
- Rate limits counted by the server itself: a change of the system's clock neither ends a window nor makes it longer. A clock set back by an hour kept a client that had reached its limit out for that hour. `X-RateLimit-Reset` is the date that the clock showed when the window started.
