### Changed

- The systemd units for `queue:work` and `schedule:work` in the deployment guide have `RestartSec=2`. Add it to yours: with systemd's default of 100 ms, a worker that ends five times within 10 seconds is not started again.

### Fixed

- A `queue:work` whose job ran past its timeout ends for a restart also when the queue's store cannot take the job back. It logged the error and went on, and after `retry_after` could run the job again itself beside the first handler, once for every try. The same goes for a job with tries left that was to fail (`failOnTimeout`, `maxExceptions`) but could not be recorded as failed or removed from the queue. Horizon and the embedded queue worker start a fresh worker in that case, and a scheduler ends or is started again as after a release that failed.
