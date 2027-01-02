### Fixed

- `Http`: a download with `sinkToFile` that failed could end with an error about the file it had left, and not with its own: on Windows a `PathAccessException` ("Cannot delete file") in place of the `ConnectionException`. The `<name>.<random>.part` of it could stay, also an empty one of an answer that failed at its very beginning.
- `daravel_mysql`: a connection that rests in the pool no longer keeps what the last request on it held in memory, when its statement had a time limit.
