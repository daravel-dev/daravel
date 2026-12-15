### Changed

- `Headers.set` and `Headers.add` check HTTP header names with a 128-byte ASCII lookup table shared within each isolate. This reduces CPU work on requests and responses while preserving the accepted names, lowercase storage and errors.
