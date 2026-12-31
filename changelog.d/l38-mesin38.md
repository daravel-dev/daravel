### Upgrade notes

- A server with a launcher (`APP_PROCESSES` above 1, or `SERVER_SWAP=true`) ends after 2 seconds when a server of the same application with the same `APP_PORT` runs on the same machine, with the same `storage/`, and is not stopping. It waited 12 seconds for its port and failed, or came up beside the other one. A script that starts the new server before it stops the old one has to turn that around, or use `serve:swap`. A server that is stopping is waited for as before. Two containers with one `storage/` count as one machine when they were given the same host name: give each its own, or its own `APP_PORT`.
- `Http`: a gzip answer that ends in the middle throws a `ConnectionException` now, where it was a successful response with a short body, as it is in Laravel. `retry` tries such a call again. Catch it where a call handled only the status. A client from `HttpClientFactory(clientFactory:)` uncompresses its answers itself, as before.

### Changed

- The start of a server with a launcher names the server of the same application that runs already, with its pid and its ports, and says what to do about it: `the server of this application with pid 4242 serves on port 8000`. It said `another program listens on port 8000`, and waited 10 seconds for it to end, though nobody had stopped it. A server with another `APP_PORT` that has a port of this one is named too.

### Fixed

- `Http`: a gzip answer that was cut short went unnoticed when the connection ended in order, or when the length that was announced was that of the cut body: status 200, a part of the body and no error, also for a download with `sink` or `sinkToFile`, which left half a file. It is a `ConnectionException` that says so now, and the file is removed.
- `daravel_native`: a connection of a client, such as that of a database driver, or a server that was opened in the moment between a failure of the native core and the turn in which this isolate hears of it was on the core that works again, and was told all the same that its connection was reset, with those of the core that had failed. The failure is told before either is opened now.
- `Http`: a redirect whose own page was compressed badly (its `Content-Encoding` says `gzip` and the body is none) failed with a `ConnectionException`, though nobody reads that page. It is followed now.
- A second start of a server with a launcher came up beside the first one, with no more than a warning about `serve:swap`, when nobody listened on the ports it wanted: the first one served on others, after a swap or with another `APP_PROCESSES`, or was starting its process again. Both answered behind the proxy, an embedded scheduler ran in both, and the first one could not swap again, for the ports it needs for that were taken. The second start fails now and names the pid of the first. Where the first one is stopping, it is waited for on the ports it has, not only on those of the second.
