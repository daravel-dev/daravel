### Fixed

- A job whose middleware had called `ctx.release(delay)` before `WithoutOverlapping` found its lock store out of reach was tried again after 5 seconds to a minute, however long that delay was: a job that was to wait for ten minutes came back after 5 seconds. It waits for its own delay now, and longer only when the wait for the store is.
