### Fixed

- An uncaught error of a timer or stream subscription that a service provider started at boot no longer ends the worker that serves (an isolate of `APP_ISOLATES`, a process of `APP_PROCESSES`, or the single one): it is logged and counted in `http_server_uncaught_errors_total` as the server's own uncaught errors are, and the worker goes on serving. One while boot still runs still fails the start, and an `OutOfMemoryError` or a `StackOverflowError` still ends the worker (#443).
