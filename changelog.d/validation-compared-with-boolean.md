### Fixed

- Validation: the message of `gt`, `gte`, `lt` and `lte` against a field that is `true` or `false` gives the size that Laravel gives it, 1 or 0, where it said "less than null characters".
