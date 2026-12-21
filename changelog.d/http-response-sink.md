### Added

- `Http.sink(disk, path)` / `PendingRequest.sink` and `sinkToFile(file)` stream the body of a successful response to a `Storage` disk or a file as it arrives, as Laravel's `sink()`, never holding it whole; `ClientResponse.bytesWritten` gives the size, the timeout and `maxResponseSize` cover the download, and a failed download keeps no partial file (#475).
- `Http.response(stream)` answers a fake with a `Stream<List<int>>` body, read once, written to the request's sink or read into the body (#475).
