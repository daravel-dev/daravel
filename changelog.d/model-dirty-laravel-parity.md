### Fixed

- `Model.increment()` and `decrement()` add to a value the model holds as text when PHP takes it for a number (`"5"` gives `6`), a `Cast.decimalString` value such as `"1.50"` included, as Laravel does; they threw a `TypeError` before. Other text throws an `ArgumentError` before anything is written (#851).
- A string that is not JSON text, set on a `Cast.json` attribute (`'hello'`), is stored as a JSON string (`"hello"`) and reads back, as Laravel stores it; it was stored as given and reading it threw a `FormatException`. A string that is JSON text (`'[1,2]'`) is still stored as it is (#851).
