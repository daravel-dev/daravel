### Fixed

- `DB.raw()` can be the value of `having()`, `whereBetween()`, `whereDate()`, `whereDay()`, `whereMonth()`, `whereYear()`, `whereJsonContains()` and `whereJsonLength()`, one of the values of `whereIn()`, and the value of a JSON path in an `update()` (`{'meta->votes': DB.raw('votes + 1')}`). It is written into the statement as it is, with its own bindings, as in Laravel; these sent it to the driver as a value, which refused it. PostgreSQL takes a `jsonb` for a JSON path and in `whereJsonContains()`: `DB.raw('to_jsonb(votes + 1)')`.
