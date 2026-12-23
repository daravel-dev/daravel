### Fixed

- `daravel_teorion`: a relation with an entry in `allowedWithColumns` is loaded with the columns of that entry (and its keys) also when the client names none (`?withs[]=author`), or loads it on the way to a nested one (`?withs[]=author.posts`), as the documentation of the list says. It was loaded whole.

### Upgrade notes

- Breaking: `daravel_teorion`: `?withs[]=author` returns only the columns `allowedWithColumns` lists for `author`. List every column the client may read, or take the entry out for the whole relation.
- Breaking: `daravel_teorion`: a relation whose entry in `allowedWithColumns` names no plain column (`users.name`) is not loaded; in strict mode it is refused. Write `name`.
