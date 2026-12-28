### Fixed

- `Cast.decimalString`, and `increment()` and `decrement()` of a column with it, work on the digits of a number, however many there are; an ordinary value is cast in a fifth of the time. The cast reads `.5e3`, and with no places `.5`, as Laravel's `decimal` cast does; both were a `FormatException`.
