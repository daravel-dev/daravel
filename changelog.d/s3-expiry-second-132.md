### Fixed

- S3: `temporaryUrl`, `temporaryUploadUrl` and `temporaryUploadForm` with `expiration: 30.minutes.fromNow` are valid for 1800 seconds, not 1799. The seven days S3 allows at most (`7.days.fromNow`) work as before.
