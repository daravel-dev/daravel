### Fixed

- `Model.increment()` and `decrement()` add to a value the model holds as text when PHP takes it for a number (`"5"` gives `6`), a `Cast.decimalString` value such as `"1.50"` included, as Laravel does; they threw a `TypeError` before. Other text throws an `ArgumentError` before anything is written (#851).
