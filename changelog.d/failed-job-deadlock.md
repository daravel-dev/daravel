### Fixed

- `database` queue: a deadlock while a failed job is moved to `failed_jobs` runs that transaction again, up to three times in all. On MySQL and MariaDB the job could be lost from both tables before, and on PostgreSQL the transaction was not tried again, so the job stayed reserved until `QUEUE_RETRY_AFTER`.
