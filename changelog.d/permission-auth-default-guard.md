### Changed

- `daravel_permission`: when `PERMISSION_GUARD` is unset or empty, the guard of roles and permissions is `AUTH_GUARD` when that is set, as spatie/laravel-permission takes `auth.defaults.guard`, and `web` otherwise. Before, it was always `web`. Daravel's own auth default (`token`, when `AUTH_GUARD` is unset) is never taken. A different guard only ever denies: a role or permission of another guard is never matched (#727).

### Upgrade notes

- Breaking: an application that sets `AUTH_GUARD` (to `jwt`, say) without `PERMISSION_GUARD` now checks and creates roles and permissions under that guard instead of `web`, so the `web` rows it has are no longer matched: `hasRole` answers `false`, `hasPermissionTo` throws `PermissionDoesNotExist`, and `assignRole` throws `RoleDoesNotExist`. The first check logs a warning that names the guards found. To keep `web`, set `PERMISSION_GUARD=web`; to move the rows, run `UPDATE roles SET guard_name = '<guard>' WHERE guard_name = 'web'` and the same on `permissions`, then `dartisan permission:cache-reset`.
