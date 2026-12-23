### Upgrade notes

- Breaking: the `doesnt_contain` rule compares each item as text, as Laravel 13 does: `doesnt_contain:1` refuses `[1]`, `[1.0]` and `[true]`, which it accepted until now since they are no strings. `false` and `null` count as the empty text.
