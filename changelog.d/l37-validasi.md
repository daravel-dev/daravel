### Upgrade notes

- `Validator.validated()` throws the `ValidationException` of a run that failed, as in Laravel, where it gave the refused input. Before the rules of a run are through, and after one that threw, it is a `StateError`, where it gave the input unchecked (Laravel runs the rules then): await `validate()`. An `after` hook may call it, and that hook or a later one can still refuse the input. `validate()`, `request.validate` and form requests are as before.
- `exists` and `unique` ask the database for `false`, as the text `0`, as Laravel does. `unique` lets a `false` through only when no row holds it, and `exists` takes one that a row holds.
- The OpenAPI document changes, and with it what `dartisan api:breaking` compares, for these rules: a wildcard below a `map` is the `additionalProperties` of an object, where it was the `items` of an array; `confirmed:repeat` asks for `repeat`, where it asked for `<field>_confirmation`; `nullable` with `in` has `null` among the values, and the field that repeats a `nullable` one takes `null`; `string|numeric` and other texts of digits are a `string`, where they were a number (a Flutter client made anew has a `String` there); a `*` beside named keys is of an object; a `regex` with a flag has no `pattern`. The server takes what it took before.

### Fixed

- `Validator.validate()` gives the data that its own run read. When the next `validate()` of the same validator began, or the input was changed, before the caller of the first went on, the first gave the data of the second, with a field in it that its own run had left out.
- `Validator.validated()` after a failed run gave the values that the rules had refused.
- `exclude` and the others leave a field out of a map whose type does not say that its keys are texts (a `Map<Object?, Object?>` or `Map<dynamic, dynamic>` from `FormRequest.prepare`) too: it stayed in `validated()`, and later rules saw it.
- `exists` refused every `false` and `unique` let every one through, whatever the table held. In a list `false` and `0` are one value for `exists`.
- `exists` and `unique` bind a number as its text on MySQL and MariaDB, as Laravel does.
- `exists:users,NULL,active,1` looks in the column named like the field, as in Laravel and as `unique` did; it asked for a column `NULL`.
- `ValidatedData.integer`, `maybeInteger`, `list<int>` and a `Field<int>` refuse a number beyond 64 bits (`1e20` under `numeric`), which they gave as 9223372036854775807.
- The JSON schema of rules, and so the OpenAPI document and the input schema of an MCP tool, takes what the server takes for a wildcard below a `map`, `confirmed` with a field, and `nullable` beside `in`.
- The JSON schema of rules has the field that confirms another once. Rules for `<field>_confirmation` beside `confirmed` gave a schema that is not valid, with the name twice in `required`, or lost those rules, by the order of the keys; two fields confirmed by one gave the type of the last.
- The JSON schema of `string|numeric`, `string|integer` and `integer|regex:...` (a phone number, a code) is that of a text. It was that of a number, which the server refuses, while the schema refused each text that the server takes. The bounds of `min` and `max` beside them are of the number and are left out.
- The JSON schema of a `regex` with a flag (`/^[a-z]+$/i`) has no `pattern`: the flag was lost, and the schema refused `ABC`. Nor has one that is no pattern of JSON Schema (`\_`), for which a validator refuses the whole document.
- The JSON schema of `min`, `max`, `size` and `between` on a text or a list has whole numbers from zero on as its lengths: `min:1.5` gave `minLength: 1.5`, and `min:-1` a negative one, which are no JSON Schema.
- The JSON schema of `present|nullable|confirmed` does not ask for `<field>_confirmation`: the server takes the field as `null` without it.
- The JSON schema of a `*` beside named keys (`prices.base` and `prices.*`) is that of an object, whose `additionalProperties` the `*` is; it was that of an array, which the server refuses. Of indexes alone (`point.0`, `point.1`) it takes a list as well as an object, as the server does; it took an object only.
