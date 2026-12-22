### Fixed

- `DARAVEL_ENGINE=native`: a streamed answer whose stream was read before (a middleware that inspects answers with `response.bodyBytes()` and passes them on) closes the connection and is logged as a failed write, as with `dart:io`. The request waited until the client went.
- `/up/ready` with a `cache` connection on a Redis server of its own (a `RedisConfig` made in code): it fails while the server that holds the sessions, or the denylist of a JWT guard, is down. It asked the `default` connection only, and answered 200 while every request with a session got a 503. A server that holds a cache and nothing else still does not take an instance out of rotation.
