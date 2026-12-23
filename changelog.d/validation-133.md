### Changed

- Validating a request costs less CPU. With its JSON body read as well, `Request.validate` runs about 40 % fewer instructions for two or ten plain fields, 60 % fewer for a list of 50 items under `items.*.id`, and 20 % fewer when it answers 422; a `FormRequest` goes the same way. The rules, the errors and their order, the messages, `failed()` and `validated()` are the same.
