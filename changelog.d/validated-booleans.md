### Changed

- `request.validated()`: `integer`, `number`, `decimal` and a `Field<int>` read a boolean as 1 or 0, as PHP's cast does, so what `in:0,1` lets through has a value. They threw a `StateError`, a 500. `request.integer('flag')` and `request.float('flag')` do so as well, as in Laravel; they gave the fallback.

### Upgrade notes

- `string` and `maybeString` of the validated data write a boolean as PHP does, `'1'` for true and `''` for false, and a whole number without a point, `'10'` for a JSON `10.0`, as `request.string` does too now. They gave `'true'`, `'false'` and `'10.0'`: compare with `data.boolean('flag')` where you compared the text.
