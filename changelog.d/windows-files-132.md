### Fixed

- `LocalDisk.move`: a move that cannot be a plain rename (onto another file system, or of a file that is held open on Windows) leaves both files as they were when it fails. A source that could be read but not deleted stayed beside its copy, which had replaced the file at the destination, and a disk that filled up half way deleted the file at the destination.
- `dartisan lint --fix`, also as `dartisan check --fix`: a file that cannot be replaced (a read-only one on Windows) leaves no `*.lint-fix.tmp` behind.
