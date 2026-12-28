### Added

- Validation: a dot behind a backslash is part of the key, as in Laravel: the rule key `r'a\.b'` is the key `a.b` of the input itself, not `b` below `a`, and so is a field that a rule names (`r'required_with:a\.b'`, `r'same:meta.a\.b'`). Errors, `failed()`, `validated()`, messages, custom names and the JSON schema have the key as `a.b`. The accessors of `validated()` read the key as the rule names it (`data.string(r'a\.b')`, `has`, `only`, `except`), and a `Field(r'a\.b')` is the key of its value, of its message (`k.on(...)`) and of its custom name (`attributes: {k: ...}`).

### Upgrade notes

- A rule key, a field that a rule names or a key given to an accessor of `validated()` with a backslash before a dot (`r'a\.b'`) was read as the key `b` below a key `a\`; it is the key `a.b` now, as in Laravel.

### Fixed

- Validation: a custom message or name of a rule key applies when the key itself holds a dot and no `*` stands for one (`items.*.a.b.required` for `r'items.*.a\.b'`), as in Laravel.
