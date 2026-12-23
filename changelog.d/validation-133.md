### Changed

- Validating a request costs less CPU. With its JSON body read as well, `Request.validate` runs about 40 % fewer instructions for two or ten plain fields, 67 % fewer for a list of 50 items under `items.*.id`, and 20 % fewer when it answers 422; a `FormRequest` goes the same way. The rules, the errors and their order, the messages, `failed()` and `validated()` are the same.

### Upgrade notes

- `Request.validate` with the body already read and no rule that waits (`unique`, `exists`) has its answer when it returns. Code that changes a nested value of the input after the call and before its `await` no longer changes what a rule below that level took (`user.name`); before, such a value got into the validated data without being checked.
