### Fixed

- The `daily` log of a process whose release a deploy has deleted, such as a `queue:work` that was not restarted, does not make the deleted directory again. The lines go on in the directory that `storage/` was a link to, or to stderr when the logs were in the release itself. With `console` or `json` in `LOG_STACK` beside it, those have the lines, and stderr does not get them again. An absolute `LOG_PATH` is used as it is, but for one inside the release that a swap of `APP_PROCESSES` replaces: the supervisor writes at the same place of the new release then.
