### Fixed

- `daravel_medialibrary`: `media:regenerate` and `media:clean` read the rows of `media` 500 at a time, by id, instead of all of them at once. `media:clean` looks for the row of a directory after it has listed the directories, so a file that is added while it runs is no longer taken for one without a row.
