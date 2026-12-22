### Upgrade notes

- Breaking: `Role.create` and `Role.findOrCreate` throw the `UniqueConstraintViolationException` of the database, no longer `RoleAlreadyExists`, when a unique index refuses the row and no role of that name is there: the primary key, with a PostgreSQL sequence left behind by an import with ids, or an index of your own. In a transaction on MariaDB with `innodb_snapshot_isolation` it is still `RoleAlreadyExists`, as nothing there can tell the two apart (#965).

### Fixed

- `Role.findOrCreate` in a transaction on MySQL, or on MariaDB without `innodb_snapshot_isolation` (on by default since 11.6), returns the role that another request committed since the transaction began, instead of throwing `RoleAlreadyExists`. With it no transaction can read such a role, so it still throws there (#965).
