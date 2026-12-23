### Fixed

- A failed job whose earlier record is in `failed_jobs` still (its worker died before it removed the job) can no longer be lost: the new record takes the place of the earlier one in one transaction. Before, the earlier one was deleted first, and a worker that died just then left the job in neither store when another worker had removed it from the queue meanwhile. The same for a job that Horizon quarantines.

### Upgrade notes

- New public name: `ReplacingFailedJobProvider`, which `DatabaseFailedJobProvider` and `MemoryFailedJobProvider` implement. With a failed job provider of your own that refuses a second record for a uuid and does not implement it, a job that fails again while its earlier record is still there keeps that record, with the earlier reason, instead of losing it for a moment.
- A failed job that comes back from a worker that died, and fails without having run again, keeps its reason but gets a new row id in `failed_jobs`. Its uuid stays: `queue:retry` takes either.
