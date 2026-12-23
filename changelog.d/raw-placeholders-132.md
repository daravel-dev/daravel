### Added

- PostgreSQL: `??` in raw SQL is the `jsonb` operator `?` (`??|` is `?|`, `??&` is `?&`), as with PDO in Laravel, in `whereRaw`, `selectRaw` and the other raw fragments, `DB.select` and `DB.statement`: `whereRaw("meta ?? 'admin' AND id = ?", [42])`.

### Fixed

- PostgreSQL: a `?` in a string, a quoted name or a comment of a raw fragment with bindings is text, as in Laravel. `whereRaw("note = 'why?' AND id = ?", [42])` turned the one in the string into the placeholder and failed with a syntax error. A binding left over because its `?` stands inside a string is refused with an `ArgumentError`. The same holds for an `orderByRaw` of several parts in an eager load with a limit, which gave the binding to the wrong part.
