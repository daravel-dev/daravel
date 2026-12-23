### Fixed

- S3: a stream of exactly one part (8 MiB) is sent as a single `PUT`, as the guide says, not as a multipart upload of one part.
