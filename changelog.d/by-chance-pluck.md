### Fixed

- `pluck()` and `value()` of a query read a column that its `select()` names from the rows of that `select()`, as Laravel does: the alias of an expression (`select(['user_id', RawExpression('count(*) as n')]).groupBy(['user_id']).pluck('n', 'user_id')`) and a column of `select(['posts.*'])` beside a join were an error of the database. A column that `select()` does not name is selected in its place, as before.
- `Response.json` writes a map whose keys are no text, such as `pluck('name', 'id')` gives, as PHP does: `{"1":"Ana"}`, and `true` and `false` are `1` and `0`. So do `phpCompatible: true`, `Response.encodePhpJson` and `streamJson`. Each threw a `JsonUnsupportedObjectError`, a `500`.
- `pluck('posts.id', 'users.id')`, two columns of one name, gives the one by the other; the key came out as the value too, as it does in Laravel.
- A sign-in by a column whose name a global scope gives to another one (`select(['users.*', 'users.nick as name'])`) is compared with the column itself.
