### Fixed

- `date_format:U` with a number that is no time, beyond 64 bits or beyond what a `DateTime` can hold (about the year 274000), is a validation error (`422`); it was a `500`.
- `distinct` compares two numeric strings that are too large for a number as text, as PHP 8 does: two different numbers of 20 digits or more, such as parcel numbers, were taken for duplicates.
- `email:dns` refuses a reserved name without a lookup in any spelling (`LOCALHOST`, `localhost.`), as it did `localhost`.
