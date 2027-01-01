### Fixed

- The message of a size rule (`min`, `max`, `between`, `size`, `gt`, `gte`, `lt`, `lte`) beside `array` or `list` is the one for items whatever was sent, as in Laravel: `tags: array|max:5` of a text says "must not have more than 5 items", not "5 characters". (`gt` and the like that compare two numbers keep the message for numbers.)
- `gt`, `gte`, `lt` and `lte` against a field that holds a number sent as text show that number as it was sent, as Laravel does (`greater than 1.50`, not `1.5`), and a number as PHP writes it (`1` for the `1.0` of a client in Dart). When the value is a list, or a text that is no number, and the field a number, they count the characters of that number, as Laravel does too: `name: gte:age` beside an age of 12 says `2 characters`, not `12 characters`.
- The checks of a client that `client:flutter` makes read null in `in` and `not_in` as the server does now, and give a size beside `array`, `list`, `numeric` or `integer` the message that the server gives.
- `exists` and `unique` of `1.0`, which is how Dart writes a whole double in JSON, look for `1` on PostgreSQL when the field has a rule for numbers (`integer`, `numeric`), as they did on MySQL. An integer column answered with an error (a `500`).

### Upgrade notes

- `in:null` refuses null and `not_in:null` takes it, as in Laravel: null counted as the text `null`. A field that may be null needs `nullable` beside its `in`.
- A message of your own for `max.string` and the like of a field with `array` or `list` is looked for under `max.array` now. The one for texts was used when a client sent a text there.
