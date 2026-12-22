### Changed

- `make:policy --model` (and `make:model --policy`/`--all`) writes a policy that refuses every ability until you decide, like Laravel's stub. It used to let everyone, guests included, `viewAny` and `view`, and every logged-in user `create`.
- `model:sync` exits 1 when the table of a model it was to sync does not exist, also with `--check` and `--dry-run`; the other models are still written. It used to print "run migrate first" and exit 0.
- `migrate` run by the global `dartisan` in a project that does not compile says how to go on when the code uses accessors that `model:sync` has yet to write, and Getting started gives the order for a new table.
- The global `dartisan` runs the generators (`make:*` and `stub:publish`) in the project's `dartisan_cli` without compiling the application, as it runs `request:sync`: about 1 second instead of 14 for `make:event` in a new project on an idle core. They also work while the application does not compile. `dart run dartisan_cli:dartisan make:...` does the same without a global `dartisan`; `dart run bin/dartisan.dart make:...` still compiles the application, and so do `make:e2e` and the generators of packages (`make:export`).
- Getting started says that a new project's `architecture_test` asks for typed columns and rules (`Post.cols.id`, a `Rules` chain) where the framework also takes strings, why, and which two lints to set to `false` to write strings; the comment in the project's `analysis_options.yaml` says the same.
- Guide, English and Indonesian: selling the last one once with a conditional `decrement` and what it returns (Database), a `Queue.fake()` test (Testing), register, login and logout with JWT and which test of a new project goes away then, and the return types of gates and policies with `create` (Authentication).
- "Database connection [...] opened." and "closed." are no longer logged at `debug` unless `DB_LOG_CONNECTIONS=true` (new; `DatabaseConfig.logConnections`): they stood in the output of every test, `migrate` and `tinker` of a new project, whose `LOG_LEVEL` is `debug`. The application's own debug lines are logged as before, and so are the warnings about a connection that fails to close.

### Upgrade notes

- Breaking: a script or CI job that runs `model:sync` (or `model:sync --check`) on a database without the tables now fails, where it passed without having compared anything: run `migrate` first. A model without the `<dartisan:accessors>` region, or with a `connection:` of its own whose table is not on the default connection, is skipped as before and does not fail the run.

- A policy that `make:policy --model` writes from now on answers `false` for `viewAny`, `view` and `create` too: open the abilities you want. The policies you have, and a stub you published with `stub:publish`, do not change; look through policies generated earlier for a `create` that still says `user != null`.
- A log that is searched for "Database connection [...] opened." needs `DB_LOG_CONNECTIONS=true`.
