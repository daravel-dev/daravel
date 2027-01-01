### Fixed

- The message of a size rule (`min`, `max`, `between`, `size`, `gt`, `gte`, `lt`, `lte`) beside `array` or `list` is the one for items whatever was sent, as in Laravel: `tags: array|max:5` of a text says "must not have more than 5 items", not "5 characters". (`gt` and the like that compare two numbers keep the message for numbers.)
- `gt`, `gte`, `lt` and `lte` against a field that holds a number sent as text show that number as it was sent, as Laravel does (`greater than 1.50`, not `1.5`), and a number as PHP writes it (`1` for the `1.0` of a client in Dart).
- `in` and `not_in` read null as nothing, as Laravel does, and no longer as the text `null`: `in:null` refuses null, and `not_in:null` takes it.
- The checks of a client that `client:flutter` makes read null the same way, and give a size beside `array`, `list`, `numeric` or `integer` the message that the server gives.
- `exists` and `unique` of `1.0`, which is how Dart writes a whole double in JSON, look for `1` on PostgreSQL when the field has a rule for numbers (`integer`, `numeric`), and on MySQL always. An integer column of PostgreSQL answered with an error (a `500`), and a text column of MySQL that holds `1` was not found.

### Upgrade notes

- A message of your own for `max.string` and the like of a field with `array` or `list` is now looked for under `max.array`.
