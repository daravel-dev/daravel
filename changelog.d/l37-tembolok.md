### Fixed

- A lock file of the `file` store that is there and cannot be read (no permission, no file descriptor left, a share that is gone) no longer counts as a free lock, so a second process does not take a lock whose holder is at work: taking, refreshing, releasing and asking for its owner throw the `FileSystemException` instead. One that Windows refuses for a moment, because another process is replacing it, is tried again for up to five seconds.
