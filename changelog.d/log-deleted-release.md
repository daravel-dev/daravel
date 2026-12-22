### Fixed

- The `daily` log of a process whose release a deploy has deleted, such as the server that `SIGHUP` swaps, does not make the deleted directory again. The lines go on in the directory that `storage/` was a link to, or to stderr when the logs were in the release itself. An absolute `LOG_PATH` is used as it is.
