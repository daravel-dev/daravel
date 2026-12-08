### Changed

- `dartisan make:request` writes its rule as a `Rules` chain (`name: Rules.required().string()`), and `dartisan new --template=api` and the starter write the password rule as one (`Rules.required().password(min: 8).confirmed()`): the same rules, with the same messages. In the api template and the starter, `GET /api/auth/me` reads the signed-in user with `?? abort(401)` instead of `!`; in both templates of `dartisan new` and the starter, `GET /api/ping` takes the time from `now()`, so `freezeTime()` applies to it. `make:factory`, `make:job` and the user factories of the api template and the starter leave out the type arguments inference supplies (`ModelFactory(`, `(f) => {`, `toJson() => const {}`).
- `dartisan new` writes an `analysis_options.yaml` that turns on the analyzer lints `prefer_final_locals` and `unawaited_futures` and the opt-in Daravel lint `string_column_name`; the starter turns on `string_column_name` as well.
- The starter's `GET /api/users/{id}` finds the user with `User.findOrFail`, so the 404 for a missing user carries Laravel's message, `No query results for model [App\Models\User] 2`, instead of `User [2] not found.`; a conformance test of the starter checks that body.

### Fixed

- The file `dartisan make:command` writes imports `dart:io` again (it was missing in 1.28.0-rc.1 to rc.3): without it, its `stdout.writeln` did not compile, and neither did the project's `bin/dartisan.dart` once the command was registered.
