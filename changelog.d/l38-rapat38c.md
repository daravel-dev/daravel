### Fixed

- A queue worker that was told to stop while it waited left the timer of that wait behind: a program that runs a `QueueWorker` of its own stayed until `--sleep` had passed, or the longer pause after an error. This concerns the `memory` and `database` queues, and drivers of your own.
