### Upgrade notes

- `Http`: a gzip answer that ends in the middle throws a `ConnectionException` now, where it was a successful response with a short body, as it is in Laravel. `retry` tries such a call again. Catch it where a call handled only the status. A client from `HttpClientFactory(clientFactory:)` uncompresses its answers itself, as before.

### Fixed

- `Http`: a gzip answer that was cut short went unnoticed when the connection ended in order, or when the length that was announced was that of the cut body: status 200, a part of the body and no error, also for a download with `sink` or `sinkToFile`, which left half a file. It is a `ConnectionException` that says so now, and the file is removed.
- `daravel_native`: a connection of a client, such as that of a database driver, or a server that was opened in the moment between a failure of the native core and the turn in which this isolate hears of it was on the core that works again, and was told all the same that its connection was reset, with those of the core that had failed. The failure is told before either is opened now.
