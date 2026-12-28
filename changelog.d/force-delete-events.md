### Added

- `model.isForceDeleting`, Laravel's `isForceDeleting()`: true while the `deleting` and `deleted` observers of a `forceDelete()` run.

### Changed

- `forceDelete()` of a model with soft deletes fires `forceDeleting`, then `deleting` and `deleted`, then `forceDeleted`, as Laravel does; it fired only the first and the last. `deleting` can cancel it too. Of a model without soft deletes `forceDelete()` is `delete()`, as in Laravel: it fires only `deleting` and `deleted`, and a `delete()` the model overrides runs, so a `Role`, a `Permission` and a `Media` take along what their `delete()` does.

### Upgrade notes

- An observer that does the same work in `deleting` and in `forceDeleting` (or in `deleted` and in `forceDeleted`) now does it twice for a `forceDelete()`: keep it in `deleting`, or ask the new `model.isForceDeleting` there. An observer of a model without soft deletes that listens to `forceDeleting` or `forceDeleted` listens to `deleting` or `deleted` instead. A `deleted` observer that saves the model (`deleted_by`, say) writes the row of a `forceDelete()` anew, as in Laravel: ask `model.isForceDeleting` or `model.exists` first. Upgrade `daravel_activitylog` and `daravel_medialibrary` together with `daravel`: beside this release the first of 1.34 writes two `deleted` activities for one `forceDelete()`, and the second deletes the media before a `deleting` observer can cancel it. In the `observers` of a model with media, put one whose `deleting` can cancel before `MediaObserver`: asked after it, it keeps a row whose media are gone.
