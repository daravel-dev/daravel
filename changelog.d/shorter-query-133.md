### Added

- `PoolWaitTeller`: a pooled database driver that says itself how long each query waited for its connection. The PostgreSQL and MySQL drivers do. A driver without it works as before; the server then learns the number from an event of every query, which costs more CPU.
