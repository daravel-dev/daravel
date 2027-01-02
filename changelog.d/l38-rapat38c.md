### Fixed

- A queue worker that was told to stop while it waited left the timer of that wait behind: a program that runs a `QueueWorker` of its own stayed until `--sleep` had passed, or the longer pause after an error. With `daravel_redis` one that was told so as the wait began also left a connection open, and the program stayed for good. A queue driver of your own that wakes a worker (`WakeableQueueDriver`) ends its waits in `stopWaiting`.
- `QueueWorker.reassign` and `resume` no longer end the longer pause that a worker takes while its queue cannot be reached: it looks at its new queues after that pause. `stop` still ends it at once. An `auto` supervisor of Horizon that moved its workers about during an outage had them ask without that pause.
