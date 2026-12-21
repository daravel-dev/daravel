### Added

- `/metrics` shows the database pools: `db_pool_connections{connection,state,worker}` (`in_use`, and `idle` on MySQL and MariaDB), `db_pool_waiting{connection,worker}` (queries and transactions waiting for a connection) and the histogram `db_pool_wait_seconds{connection}`. The gauges are per worker isolate, since each has its own pool (`sum without (worker)` gives the process); the histogram is summed over the workers. On PostgreSQL they count while `/metrics` is enabled; MySQL and MariaDB count them always. A pooled driver says how its pool is used by implementing `PoolReportingDriver` (`PoolUsage`), which `PostgresDriver` and `MySqlDriver` do, and `DatabaseManager.poolUsage()` collects them for the open connections.
- `/metrics` shows the operations of every cache store, `cache_operations_total{store,result}` (`hit`, `miss`, `write`, `forget`), summed over the workers. A repository counts them in `CacheRepository.stats` (`CacheStats`, read-only counters that a hit increments without allocating anything: measured, the same bytes and time per hit on the memory store as before, AOT). `CacheManager.statistics` gives them by store.
- `CacheHit` and `CacheMissed`, Laravel's events, with their base `CacheEvent`: a read (`get`, `has`, `many`, `remember`, `flexible`) dispatches them while one of them is listened to (a listener, a stream or `Event.fake()`), with the store's name, the key as given and the tags; a read nobody listens to dispatches nothing. The stores of the application's `CacheManager` dispatch them to its event dispatcher.
- `MetricsRegistry.counter` and `gauge` take `collectSeries:`, labelled series read at render time (`MetricSeries`), and `Histogram.labelled` gives one series of a histogram (`LabelledHistogram`) whose labels are joined once. `AppMetrics.poolWait` is the series a pooled driver observes its waits in.

### Fixed

- PostgreSQL: a statement that leaves a transaction open on a pooled connection (`DB.unprepared('BEGIN')` outside `DB.transaction`) fails with the pool's `PgException` also when the query asks the pool for its connection itself (a request handler under `HTTP_MAX_CONCURRENCY=auto`, a query listener (`DB.listen`), `/metrics` enabled). Its connection was discarded with the transaction without a word, so the statements after it ran outside the transaction the code expected.

### Upgrade notes

- With `METRICS_ENABLED=true`, every PostgreSQL query asks the pool for its connection itself, as a request handler already did under `HTTP_MAX_CONCURRENCY=auto`. `package:daravel` now needs `package:postgres` 3.7.0 or later, which tells it the transaction status a statement leaves.
- `CacheStats`, `CacheEvent`, `CacheHit`, `CacheMissed`, `PoolReportingDriver`, `PoolUsage`, `LabelledHistogram` and `MetricSeries` are new public names of `package:daravel/daravel.dart`: a file that imports one of them and another library with one of those names has to hide one of the two.
