### Changed

- `validated()` gives an `array`, `list` or `map` that has rules below it with the keys that have rules, as Laravel does since 9. With no rule below it, it is given whole, as before.

### Added

- `Validator.includeUnvalidatedArrayKeys()`, Laravel's: `validated()` gives such an array whole again. `Validator.excludeUnvalidatedArrayKeys()` is the default.

### Fixed

- An element of a list that an exclude rule leaves out (`'items.*': 'exclude_if:…'`) is not in `validated()` when the list has a rule of its own, and the rules after it see it as missing, `in_array` and `distinct` too, as a key of an object always was. The other elements keep their index, with `null` in its place.

### Upgrade notes

- Breaking: `validated()` gives an `array`, `list` or `map` that has rules below it with the keys that have rules (`'user': 'array', 'user.name': 'string'` gives `user` with `name` alone), as Laravel does since 9; before, it was given whole. If your application reads other keys of it, name them in the rules, or call `Validator.includeUnvalidatedArrayKeys()` in the `boot` of a provider. A parent none of whose named keys were sent is not there at all, so `data.map('user')` throws: add `required` to one of the keys, or ask `data.has('user')` first. A key with only `Rules.forEachNested` gives the keys that names, too.
