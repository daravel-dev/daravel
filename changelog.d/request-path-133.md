### Changed

- A request costs the framework less on every HTTP engine: the access line is put together only when a handler of the logger takes `info`; a route without parameters is found by its path; the clock is read less often; the log context and `Request.uri` are put together when something asks for them, with what the request came with; and the headers of an answer that the kernel makes itself (of a map, a list, a text) are not copied for each header that is added, nor are the headers that Daravel adds by itself checked character by character each time. The time in the access line counts from the arrival. A `Response` of the application is still copied, so one that is given to every client keeps nothing of any of them.

### Upgrade notes

- For authors of a database driver: in work that a handler left behind (a timer, a query that nothing awaits), `ConnectionWaits.current` is now `null` once the handler's turn is over, where it was a turn that no longer counted anything.
