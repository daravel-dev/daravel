### Fixed

- `queue:retry` and Horizon's retry give a job with `retryUntil` a new window, as Laravel does. Before, a job retried after its window had passed failed at once with `MaxAttemptsExceededException`, without running.
- A job on the `database` queue released for part of a second waits for the next whole one. Before, the part was cut off: a rate limited job (`RateLimitedJob`) was reserved up to hundreds of times in the last second of its window, which used up its `tries`, or the 255 attempts the queue can count, and failed it without running.
- `horizon:terminate` gives running jobs `HORIZON_SHUTDOWN_TIMEOUT` seconds before it kills their workers, as `SIGTERM` does and the guide says. Before, it always gave them 30.
- Horizon does every command sent to it, in order. Before, two commands within a second, such as `horizon:pause-supervisor` for two supervisors in a row, left only the last one, though both said they were sent.
- `schedule:work` and the embedded scheduler, started again within a minute, no longer run a second time the tasks of that minute that had begun; the others run. A `dailyAt('00:00')` task ran twice when a deploy restarted the scheduler at 00:00:20. The notes are in the default cache store, which has to outlive the process. A closure without a name still runs again: give it one with `named()`.
