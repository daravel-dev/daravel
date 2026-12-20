### Added

- `TestResponse.assertJsonPathExists(path)` of `daravel_test`: passes when something, `null` included, is at the dot-notation path, and fails when the path is missing. `assertJsonPath(path, null)` still passes for a missing path, as Laravel's does; add `assertJsonPathExists` to pin a field that may be `null` (#872).
- When a path leads nowhere, `assertJsonPathExists`, `assertJsonPath`, `assertJsonCount` and `assertJsonStructure` name the segment that failed and what was there: a missing key and the keys of the object (at most 20), an index out of range or a segment that is not an index and the length of the list, or a value that is neither an object nor a list. `assertJsonMissingPath` shows the value it found, also `null`. Which assertions pass and fail does not change (#872).
