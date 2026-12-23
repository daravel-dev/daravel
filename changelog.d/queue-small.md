### Fixed

- `queue:retry` and Horizon's retry give a job with `retryUntil` a new window, as Laravel does. Before, a job retried after its window had passed failed at once with `MaxAttemptsExceededException`, without running.
- A job on the `database` queue released for a delay with part of a second (`ctx.release(Duration(milliseconds: 1500))`, the rest of a rate limit window) is due at the next whole second after it, never before. Before, the part was cut off: a rate limited job (`RateLimitedJob`) was reserved up to hundreds of times in the last second of its window, which used up its `tries`, or the 255 attempts the queue can count, and failed it without running.
- `horizon:terminate` gives the running jobs of `dartisan horizon` `HORIZON_SHUTDOWN_TIMEOUT` seconds before it kills their workers, as `SIGTERM` does and the guide says. Before, it always gave them 30, as it still does under a Horizon embedded in `serve`.
- Horizon does every command sent to it, in order. Before, two commands within a second, such as `horizon:pause-supervisor` for two supervisors in a row, left only the last one, though both said they were sent.
- `schedule:work` and the embedded scheduler, started again within a minute, no longer run a second time the tasks of that minute that had begun; the others run. A `dailyAt('00:00')` task ran twice when a deploy restarted the scheduler at 00:00:20. The notes are in the default cache store, which has to outlive the process. A closure without a name still runs again: give it one with `named()`.
- A `WithoutOverlapping` job no longer uses up its tries within seconds while the store of its locks is down: each try waits 5 seconds and then longer, up to a minute, and does not count towards `maxExceptions`. A job with `retryUntil` of an hour reached the 255 attempts the queue can count in 5 seconds and failed without running.
- A `WithoutOverlapping` job that has run is not run again when its lock cannot be released: that is logged, and the lock ends after `expiresAfter`.
- A debounced job taken while the store of the debounce keys is down is no longer lost. It waits between its tries, as a `WithoutOverlapping` job does, and runs on its last one, even when a newer dispatch may have replaced it. Before, it waited for `retry_after`, and with `tries: 1` (the default) then failed with `MaxAttemptsExceededException` without running. A dispatch while that store is down still throws.

### Upgrade notes

- Breaking: a job on the `database` queue released for a delay with part of a second is due up to a second later than before. A test that travels exactly that delay finds no job: let it travel on to the whole second.
