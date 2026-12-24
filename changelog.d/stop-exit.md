### Fixed
- `APP_PROCESSES`: a child whose parent is gone exits with 0 whatever its stop meets; an error there could leave it running, on its port
- What the log says when something keeps the process of a stopped server running is written also by a log handler that uses a facade
