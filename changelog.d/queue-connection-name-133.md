### Fixed

- A failed job is retried on the queue connection it came from. `failed_jobs` named the kind of the driver (`database`, `redis`) instead of the connection the application registered it as (`withQueueDriver('tenant_b', ...)`), so `queue:retry` and Horizon's retry pushed the job of a second database or Redis onto the connection of that name, and deleted the record. Horizon records a job it quarantines the same way.

### Upgrade notes

- With a queue connection whose name is not that of its driver, `JobContext.connection`, the `connection` of the queue's events and of a new `failed_jobs` row are now the name of the connection. A row written before still names the driver: retry it after you set its `connection` column. A `QueueDriver` of your own no longer has to answer the connection's name in `name`.
- `HorizonMaster` takes the name of the default queue connection as `defaultConnection`, for an application that builds one itself.
