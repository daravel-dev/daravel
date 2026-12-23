### Fixed

- `date_format:U` with a number that is no time, beyond 64 bits or beyond what a `DateTime` can hold (about the year 274000), is a validation error (`422`); it was a `500`.
