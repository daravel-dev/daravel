### Fixed

- `daravel_medialibrary`: the files of a media deleted in a transaction are deleted once it has committed. A rollback, such as one after a `singleFile()` collection took a new file, brought the row back without its files (#845).
