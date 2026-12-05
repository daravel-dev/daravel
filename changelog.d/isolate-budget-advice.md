### Added

- `serve` and `dartisan doctor` say when more isolates of one process can be busy at once than the Dart VM runs at a time (#574). The isolates of a process are one group for the VM, which runs 16 of them at the same time with its default flags, the main isolate among them, and half of `--new_gen_semi_max_size` (megabytes) with that flag; one more isolate that has work to do waits for another one, also when cores are idle. Counted are the HTTP isolates (`APP_ISOLATES`), for each of them its hashing isolates (`HASH_CONCURRENCY`, by default one per processor; every HTTP isolate has a pool of its own) and its `Concurrency` workers, the main isolate next to several HTTP isolates, and the embedded queue worker, scheduler and workers. `serve` logs a warning at its start in production, from the flags its own VM was started with; `doctor` shows a note, which never fails `doctor --production`, from `DART_VM_OPTIONS` in the environment it runs in. Nothing else changes: no default is different and no isolate is started or held back.
- `package:daravel`: `isolateBudgetAdvice`, `isolateRunBudget`, `defaultIsolateRunBudget`, `vmOptions` and `ServeOptions.embeddedIsolates`; `dartisan_cli`: `DoctorCommand(dartVmOptions:)`.
- Deployment guide, "Concurrency": which isolates of a process count, what was measured, and the four ways to stay within the number (a lower `HASH_CONCURRENCY`, processes, `DART_VM_OPTIONS=--new_gen_semi_max_size`, fewer isolates in blocking native calls).

### Changed

- The advice for `APP_ISOLATES=1` on a machine with several cores (`isolateSizingAdvice`: the notice of `serve` in production and the note of `dartisan doctor`) no longer says "about the number of cores" without a bound: it names the 16 isolates the VM runs at a time, and `APP_PROCESSES` and `DART_VM_OPTIONS=--new_gen_semi_max_size` for more.

### Upgrade notes

- A production server whose configuration lets more isolates be busy at once than the VM runs at a time logs one warning at its start that it did not log before (with the defaults: one HTTP isolate on twelve cores or more, two or more HTTP isolates on four cores or more). It names the count and what to change; a deployment that treats any warning in the log as a failure sees it until `HASH_CONCURRENCY`, `APP_ISOLATES` or `DART_VM_OPTIONS` is set.
- New public names in `package:daravel`: `isolateBudgetAdvice`, `isolateRunBudget`, `defaultIsolateRunBudget`, `vmOptions`. An application that declares one of these names itself and imports `package:daravel/daravel.dart` without a prefix must hide it or rename its own.
