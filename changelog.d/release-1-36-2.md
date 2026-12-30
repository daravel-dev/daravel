### Changed

- `daravel_mcp`: a `{name}` of a resource template does not match a value that holds a `/` or a `\`, in whichever form the URI writes them, as the guide says of it. Neither does any variable match a NUL or bytes that are no UTF-8. The resource is not found then. A template whose value may hold them has `{+name}`.

### Upgrade notes

- `daravel_mcp`: write `{+name}` in the URI template of a resource whose ids hold a `/` or a `\`, and check in the handler, or with `rules`, what a value that becomes a part of a path may be.
- `Response.stream(DB.table('users')…streamJson())` as the guide had it in "Responses" writes every column of the table, those that a model hides among them. An application that took the sample over names the columns with `select([...])`; the guide does so now.

### Fixed

- `daravel_mcp`: what a stateful endpoint keeps for the requests of a batch ends with the batch, also when two of them have one `id`.
- Validation: on MySQL and MariaDB `exists` and `unique` give the database a number, or `true`, as a text, as Laravel does. A column of texts is compared with it as a text, and one of numbers as before.
- Auth, `daravel_permission`: on SQLite a key that is a text of more digits than 64 bits hold is refused where the column of the token or of the assignment is one of whole numbers, as other texts are since 1.36.1.
- Auth: when a user signs in twice at once and the sign-in makes their password a new hash, both sessions and remember cookies fit the hash that is stored. Since 1.36.1 the later one was signed out by `auth.session`.
- Auth, `daravel_permission`: the text `null` is a key like any other, in a JWT and in the commands that give a role. Since 1.36.1 it was an internal error.
- Auth: `ModelUserProvider.retrieveByCredentials` does not find a user by `true` or `false` in a column of texts, but where it holds `1` or `0`.
