### Changed

- `daravel_permission`: a rollback of `AddPermissionTeamFields` still changes no table, as that of Spatie's migration, but logs a warning when roles or permissions are given in more than one team: with `PERMISSION_TEAMS` off each of them holds everywhere, and the same role given to a model in two teams is one (#965).
- `daravel_permission`: `permission:create-role`, `permission:assign` and `permission:revoke` with `--team` while `PERMISSION_TEAMS` is off say so and change nothing (exit code 1), as Laravel's commands do. They left the team out, so the role held everywhere.

### Upgrade notes

- `daravel_permission`: `CreatePermissionTables` no longer passes over a database that has a table `permissions` but not `roles`, `model_has_roles`, `model_has_permissions` and `role_has_permissions`: it throws and names what is missing.
- `daravel_permission`: a script that calls `permission:create-role`, `permission:assign` or `permission:revoke` with `--team` while `PERMISSION_TEAMS` is off gets exit code 1 now; leave `--team` out, or turn teams on.

### Fixed

- `daravel_permission`: `AddPermissionTeamFields` keeps the type, the length and the collation of the columns of `model_has_roles` and `model_has_permissions` on MySQL, MariaDB and PostgreSQL. It copied them into columns of the default kind, whose primary key took two model types for one that a `utf8mb4_bin` column keeps apart, and a longer `model_type`, a `CHAR(36)` model key or an `INT UNSIGNED` role key stopped it part way. A run that 1.36.0 left there is finished by the next.
- `daravel_permission`: on MySQL and MariaDB a `roles_global_role_names_unique` over the beginning of a name only (`name(50)`) is made again over the whole name; it refused two global roles whose names begin alike. On PostgreSQL one whose collation is not that of the column (`name COLLATE "C"` over a column that takes `Admin` for `admin`) is made again too (#965).
- `daravel_permission`: a role or a permission that is changed and saved (`save()`, `update()`) forgets the cached roles and permissions, as Spatie's `RefreshesPermissionCache` does. Checks went by the old name for up to `PERMISSION_CACHE_TTL`.
- `daravel_permission`: `syncRoles` and `syncPermissions` run in a transaction, as in Laravel: one that fails (a role deleted meanwhile) leaves the roles and permissions there were, not none. Of two at the same moment one holds; both had read what there was before, and left what the other one gave.
- `daravel_permission`: `CreatePermissionTables` throws when `permissions` is there and another of its tables is not, naming those that are missing. On MySQL and MariaDB, which keep each table a stopped run made, the next run was recorded as done without them.
- `daravel_permission`: `Role.replicate()` leaves out the generated column `global_role`, which MySQL before 8.0.13 shows among a role's attributes; saving the copy failed. The guide says what to write in Laravel (#965).
