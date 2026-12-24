### Fixed

- A request that waited for a handler (`HTTP_MAX_CONCURRENCY`) when the server was stopped with force, or when `SHUTDOWN_TIMEOUT` was over, is not started any more. Its connection was closed, and its handler ran all the same once the one before it had ended: whoever sent it again had it done twice. Since 1.29.0.
