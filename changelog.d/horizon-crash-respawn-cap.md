### Fixed

- Horizon: a worker that crashed, was killed, ended on its own or was recycled for `HORIZON_MEMORY_LIMIT` is not replaced when its pool already has `maxProcesses` live workers. Before, the delayed replacement of a crashed or killed worker of an `auto` supervisor was started even when an evaluation had already filled the pool to `maxProcesses`, and the pool went past it until the next evaluation stopped the extra worker.
