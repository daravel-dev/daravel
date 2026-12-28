### Changed

- `request.validated()`: `integer`, `number`, `decimal` and a `Field<int>` read a boolean as 1 or 0, as PHP's cast does, so what `in:0,1` lets through has a value. They threw a `StateError`, a 500. `request.integer('flag')` and `request.float('flag')` do so as well, as in Laravel; they gave the fallback.
- `request.validated()`: a `Field<String>` reads a number or a boolean as its text, as `string` does. Wherever the rules have no `string`, it threw a `StateError`, a 500, and a `Field<String?>` gave null.
- `request.validated().list<int>('ids')` reads each item as a `Field<int>` is read, so `ids[]=1&ids[]=2` of a form is `[1, 2]`. The texts of a form failed with a `TypeError`, a 500, as soon as one was used. An item that has no such value is a `StateError` that names it (`ids.1`); an empty text is null in a `list<int?>`, and in a list of any other type that can be null, but for texts.

### Upgrade notes

- `string` and `maybeString` of the validated data write a boolean as PHP does, `'1'` for true and `''` for false, and a whole number without a point, `'10'` for a JSON `10.0`, as `request.string` does too now. They gave `'true'`, `'false'` and `'10.0'`: compare with `data.boolean('flag')` where you compared the text.
- `list<T>()` of the validated data is a new list and reads all its items at once. It was a view of the validated one: an item of another type failed only where it was used, and what was written into the list showed up in the validated data.
