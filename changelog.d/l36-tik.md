### Changed

- A quiet server uses less CPU with `HTTP_MAX_QUEUE_DELAY` (on in production) or `HTTP_MAX_CONCURRENCY=auto`: the timer that measures how late a worker is stops a few ticks after the last request and no longer runs for a whole second after each one, and an open stream that writes nothing (server-sent events of a chat) does not keep it running. Under load nothing changes; when something other than a request holds up a worker that was at rest, a few more of the requests that wait for it are let in than before.
