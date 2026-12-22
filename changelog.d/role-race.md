### Upgrade notes

- `Role.create` and `Role.findOrCreate` throw the `UniqueConstraintViolationException` of the database, no longer `RoleAlreadyExists`, when a unique index refuses the row and no role of that name is there: the primary key, with a PostgreSQL sequence left behind by an import with ids, or an index of your own (#965).

### Fixed

- `Role.findOrCreate` in a transaction on MySQL, or on MariaDB before 11.6, returns the role that another request committed since the transaction began, instead of throwing `RoleAlreadyExists`. MariaDB from 11.6 on lets no transaction read such a role (`innodb_snapshot_isolation`), so it still throws there (#965).
