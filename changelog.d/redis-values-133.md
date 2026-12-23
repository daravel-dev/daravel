### Changed

- Sessions, encrypted values and the values of a Redis cache in PHP's `serialize()` form are read and written with fewer steps: no pattern for each key, no copy of each text. What is written is the same, byte for byte.

### Fixed

- Redis cache: a value that says a text is shorter than nothing (`s:-1:"";`, written by something else) is read as text, where reading it threw a `RangeError`.
