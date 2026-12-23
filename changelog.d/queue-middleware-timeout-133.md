### Fixed

- The `timeout` of a job covers its middleware, as Laravel's does. It was armed when the handler began: a middleware that waited for ever, such as `WithoutOverlapping` for a lock store that does not answer, kept the job reserved for ever, and its worker neither took another job nor stopped when told to. Such an attempt now fails or is released at the timeout, and its handler does not begin when the middleware goes on later.

### Upgrade notes

- The time a job's middleware takes now counts towards `timeout` (and `--timeout`): give a job more time whose middleware waits, for a lock or a rate limit, before it calls `next()`. Middleware still gets the `TimeoutExceededException` of a handler past its timeout from `next()`; it now has 5 seconds to return after that.
