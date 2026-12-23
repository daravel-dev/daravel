### Fixed

- `daravel_s3`: a server that compresses its answers, as some versions of MinIO do, no longer breaks the disk. `files`, `allFiles`, `directories`, `deleteDirectory`, the deletion of several files and an upload in several parts failed there with a `FormatException`, and an error lost its code and message. Objects stored with `Content-Encoding: gzip` come back as they are stored, as before.
