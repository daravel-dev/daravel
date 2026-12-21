### Changed

- Under a supervisor, a `/metrics` scrape merges the workers' metrics on the worker being scraped instead of on the coordinator: `MetricsService` answers the new `snapshots` operation with each worker's snapshot as it was published (and the coordinator's own numbers), so the coordinator's event loop, which answers every rate limit and lock, no longer decodes and merges every worker's series on each scrape. `collect` still answers the merged metrics (#148).
