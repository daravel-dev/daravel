### Fixed

- `database` queue: a deadlock while a failed job is moved to `failed_jobs` runs that transaction again, up to five times. On MySQL and MariaDB the job could be lost from both tables before, and on PostgreSQL it stayed reserved until `QUEUE_RETRY_AFTER` and then failed as "attempted too many times", without the error it had failed with.
