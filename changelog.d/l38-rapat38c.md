### Fixed

- A queue worker that was told to stop while it waited left the timer of that wait behind: a program that runs a `QueueWorker` of its own stayed until `--sleep` had passed, or the longer pause after an error. This concerns the `memory` and `database` queues, and drivers of your own that do not wake a worker; one that does (`WakeableQueueDriver`) ends its waits in `stopWaiting`.
- `QueueWorker.reassign` and `resume` no longer end the longer pause that a worker takes while its queue cannot be reached: it looks at its new queues after that pause. `stop` still ends it at once. An `auto` supervisor of Horizon that moved its workers about during an outage had them ask without that pause.
