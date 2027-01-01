### Fixed

- `Http.sinkToFile`: a download whose answer failed at its very beginning could leave an empty `<name>.<random>.part` beside the file it was to write, and on Windows it could throw a `PathAccessException` ("Cannot delete file") instead of the `ConnectionException` that says what had failed.
