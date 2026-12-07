### Fixed

- Horizon: a worker that crashed, was killed, ended on its own or was recycled for `HORIZON_MEMORY_LIMIT` is replaced only while its pool has fewer workers than the master last gave it. Before, the delayed replacement of a crashed or killed worker of an `auto` supervisor was started even when an evaluation had already filled the pool again, so the pool went past `maxProcesses` until the next evaluation stopped the extra workers.
