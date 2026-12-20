### Fixed

- `in_array` read a data key that holds a dot as levels: under its parameter a key `a.b` stood for the key `b` of `a` (`in_array:a.*` took the value of a key `a.x`), and where the two were both in the input (`{"a.b": 1, "a": {"b": 2}}`) only the later of the two values was compared. A key that holds a dot is now one key, as Laravel's placeholders make it and as the validator and `distinct` read it since #832: a `*` of the parameter takes it whole, a dot of the parameter matches only a nesting dot, and every value the parameter matches is compared. As in Laravel, a rule key or parameter has no way to escape a dot (#852).

### Upgrade notes

- Breaking: `in_array` no longer reads a data key that holds a dot as levels (see Fixed): `in_array:a.b` reads the key `b` of `a` only, and `in_array:a.*` no longer takes a key `a.x` beside `a`. A parameter that meant such a key needs a `*` in place of its dot (`in_array:a*x`), as in Laravel.
