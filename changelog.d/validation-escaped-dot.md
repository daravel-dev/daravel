### Added

- Validation: a dot behind a backslash is part of the key, as in Laravel: the rule key `r'a\.b'` is the key `a.b` of the input itself, not `b` below `a`, and so is a field that a rule names (`r'required_with:a\.b'`, `r'same:meta.a\.b'`). Errors, `failed()`, `validated()`, messages, custom names and the JSON schema have the key as `a.b`.

### Upgrade notes

- A rule key or a field that a rule names with a backslash before a dot (`r'a\.b'`) was read as the key `b` below a key `a\`; it is the key `a.b` now, as in Laravel.

### Fixed

- Validation: a custom message or name of a rule key applies when the key itself holds a dot and no `*` stands for one (`items.*.a.b.required` for `r'items.*.a\.b'`), as in Laravel.
