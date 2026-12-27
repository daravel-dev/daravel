### Added

- `model.isForceDeleting`, Laravel's `isForceDeleting()`: true while the `deleting` and `deleted` observers of a `forceDelete()` run.

### Changed

- `forceDelete()` of a model with soft deletes fires `forceDeleting`, then `deleting` and `deleted`, then `forceDeleted`, as Laravel does; it fired only the first and the last. `deleting` can cancel it too. Of a model without soft deletes `forceDelete()` is `delete()`, as in Laravel: it fires only `deleting` and `deleted`, and a `delete()` the model overrides runs, so a `Role`, a `Permission` and a `Media` take along what their `delete()` does.

### Upgrade notes

- An observer that does the same work in `deleting` and in `forceDeleting` (or in `deleted` and in `forceDeleted`) now does it twice for a `forceDelete()`: keep it in `deleting`, or ask the new `model.isForceDeleting` there. An observer of a model without soft deletes that listens to `forceDeleting` or `forceDeleted` listens to `deleting` or `deleted` instead. Upgrade `daravel_activitylog` together with `daravel`: that of 1.34 writes two `deleted` activities for one `forceDelete()` beside this release.
