### Upgrade notes

- With the opt-in `prefer_sql_identifier` on, `dartisan lint` and the editor plugin no longer report the name of a typed column (`Post.cols.userId.name`, or `cols.userId.name` inside the model); a `// daravel-lint-ignore: prefer_sql_identifier` written for one now silences nothing and can go. Another `.name` (`field.name`, `author.profile.name`) is still reported, and the editor plugin, which knows the types, accepts the name only when the column is a `ModelColumn` (#707).

### Fixed

- `prefer_sql_identifier` reported `Post.cols.userId.name` passed to `whereIn`, `whereNotIn`, `whereNull`, `whereNotNull` and the `orWhere*` variants, which take a `String`, so the typed column's name is how the `ModelColumn` docs say to pass it there; the rule now accepts the name wherever it accepts the typed column itself (#707).
