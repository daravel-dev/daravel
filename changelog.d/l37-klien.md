### Fixed

- HTTP client: with `retry()`, a request that was answered is no longer sent again because the disk of `sink()` failed with a `ConnectionException` of its own, as one behind S3 does; a `POST` that had charged a card charged it once more. The error of the disk comes out as it is.
