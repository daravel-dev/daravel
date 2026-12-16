### Added

- `/metrics` shows two gauges for `HTTP_MAX_CONCURRENCY`, one series a worker: `http_handler_limit`, the limit the worker applies (with `auto`, the one it chose: 65536, or the upper bound given, while it holds nobody back), and `http_requests_waiting`, the requests that wait for a handler turn right now. A worker without a limit has neither. `ServerEngine` takes the callbacks `onHandlerLimit` and `onWaiting` for them, and `AppMetrics` has `handlerLimit`, `waiting`, `recordHandlerLimit` and `recordWaiting`.
