### Added

- `daravel_permission`: `givePermissionTo`, `revokePermissionTo` and `syncPermissions`, of a role and of a model, take a permission by its id as well, as `assignRole` takes a role and as Spatie does. `Permission.findById` finds one.

### Upgrade notes

- `daravel_permission`: a whole number given to `givePermissionTo`, `revokePermissionTo` or `syncPermissions` is an id; it was read as the name of a permission. A text of digits is a name still.
