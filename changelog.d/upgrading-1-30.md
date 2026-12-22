### Added

- Guide: [Upgrading to 1.30](docs/guide/upgrading.md#upgrading-to-130), in English and Indonesian.

### Upgrade notes

- `BulkWrite`, `BulkWriteGuard`, `BulkWriteKind`, `CancellationListener`, `ClientPart`, `EmbeddedQueueWorkers`, `MaxBytesRule` and `SseStateChannel` are new public names of `package:daravel/daravel.dart`, and `ReadOnlySessionMiddleware` of `package:daravel_session/daravel_session.dart`: a file that imports one of them and another library with that name has to hide one of the two.
- `appFolderFiles`, `duplicateModelClasses` and `inAppFolder` are new public names of `package:daravel_lints/daravel_lints.dart`, and `ScheduleInterruptCommand`, `SkippedField`, `cleanImportPaths`, `generatedPlan`, `scheduleCleanup` and `tinkerImports` of `package:dartisan_cli/dartisan_cli.dart`: a file that imports one of them and another library with that name has to hide one of the two.
