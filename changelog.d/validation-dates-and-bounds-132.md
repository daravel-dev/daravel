### Fixed

- `date` and the rules that compare dates refuse a day that does not exist, as Laravel does. `2025-02-29` passed, and `validated().dateTime('day')` gave the 1st of March; so did `2025-13-01` and `10:60`.
- `min`, `max`, `between` and `size` compare a number sent as text by all its digits, as Laravel does. `1.0000000000000001` passed `max:1`, for the double nearest to it is 1.
- The rules that several keys give one field (`items.*.qty` and `items.0.qty`) are its rules together, as Laravel merges them: `numeric`, `nullable`, `sometimes` and `bail` under one key count for the rules of the other. Each key's rules ran alone, so `max:5` measured `'100'` by its length.
- `required_if:items.*.flag,true` reads `true` as a boolean only for an element whose own `flag` has a `boolean` rule, where `Rules.forEach` gives the elements different rules.

### Upgrade notes

- Breaking: an input with a day that does not exist (`2025-02-29`), or with a number that is over a bound only in a digit a double does not hold, is a `422`. `validated().maybeDateTime` gives null for such a day.
- Breaking: where several keys reach one field, their rules run together, at the place of the first key: `numeric` under one makes `max` under another compare the number, and a `sometimes` or `nullable` counts for all of them.
