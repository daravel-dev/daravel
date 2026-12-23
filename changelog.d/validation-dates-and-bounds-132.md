### Fixed

- `date` and the rules that compare dates refuse a day that does not exist, as Laravel does. `2025-02-29` passed, and `validated().dateTime('day')` gave the 1st of March; so did `2025-13-01` and `10:60`.
- `min`, `max`, `between` and `size` compare a number sent as text by all its digits, as Laravel does. `1.0000000000000001` passed `max:1`, for the double nearest to it is 1.

### Upgrade notes

- Breaking: an input with a day that does not exist (`2025-02-29`), or with a number that is over a bound only in a digit a double does not hold, is a `422`. `validated().maybeDateTime` gives null for such a day.
