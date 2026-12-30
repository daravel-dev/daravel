### Upgrade notes

- `dartisan db:transfer --truncate` stops, with no row changed, when emptying the target tables would delete or change rows of a table that is not copied (its foreign key says `ON DELETE CASCADE`, `SET NULL` or `SET DEFAULT`; SQLite and PostgreSQL), as with `--tables=users` and posts in the target: copy that table too, or empty it yourself.
- `dartisan db:transfer --truncate` locks the tables that it empties on PostgreSQL: others can write to them only after the copy has ended.
- `dartisan db:transfer` refuses with exit code 64 a source and a target that are one database under two names: the same SQLite file by another path or link, `localhost` and `127.0.0.1`, or a port left out and the default one.
- `dartisan model:sync` follows `createdAt:`, `updatedAt:`, `deletedAt:`, `timestamps:` and `softDeletes:` of a model's definition: after the next sync a timestamp under another name has no setter and is no parameter of `createWith()` and `updateWith()`, and a `created_at` that the framework does not write has both; it is required in `createWith()` when it is `NOT NULL` without a default.
- `expectNoImports()` of `daravel_test` fails when its directory does not exist (Git keeps no empty one either): correct the name, or remove the check.

### Fixed

- `dartisan db:transfer --truncate --tables=…` no longer deletes rows of other tables of the target through their foreign keys without a word: it names these tables and stops.
- `dartisan db:transfer` knows its own database by another path, link or loopback address, instead of emptying the source.
- `dartisan db:transfer --chunk=0`, or a chunk that is no number, is a usage error before anything is touched; the target was migrated first and the command then ended with an error of Dart.
- `dartisan test:stress` ends when the application stops answering: a request that gets no answer, or no further part of it, for 30 seconds is one without a response, and a probe before the rounds ends the command and names the route it asked. Both waited for ever.
- `dartisan test:stress` leaves out only `auth_me`, with a note, when `/api/auth/register` answers something that is no JSON object or has no token, instead of saying that the application cannot be reached.
- `dartisan test:stress` counts the unexpected statuses of a scenario that expects a 5xx: with `--expect=503`, two 503 and one 404, the 404 was not named.
- `dartisan mcp:serve` answers a line that is no UTF-8 with a parse error and serves the next one; the server ended before.
- The MCP tools `last_error` and `read_logs` read a log file from its end and only as far as they need, instead of the whole file into memory, and a byte that is no UTF-8 in it no longer makes them fail.
- `dartisan model:sync` writes no accessor for a column named like a method of `Model` or a static of the class (`load`, `update`, `related`, `definition`, `query`): the model did not compile. The column stays in `cols`, and a warning names it.
- `dartisan model:sync` takes the names of the timestamps from the definition: with `createdAt: 'made_on'` the column gets no setter and is no parameter of `createWith`, and a `created_at` of a model with `timestamps: false` is a column like any other.
- `dartisan model:sync --reset-regions User Post` empties the regions of every named model, not only of the first, and says with exit code 1 which name no model has.
- `dartisan build --no-sqlite` keeps what somebody changes in `pubspec.yaml` while it compiles; it wrote the file of before the build back, and a dependency added meanwhile was gone.
- `dartisan build --no-sqlite` takes its `hooks:` section out of `pubspec.yaml` also when it is ended by Ctrl+C or a `SIGTERM`, and the next build does so after a `SIGKILL`; the section stayed, and `dart test` had no bundled SQLite from then on.
- `dartisan mcp:serve` answers other requests while `run_command` runs: a command that takes long or hangs blocked every tool and `ping`. A command that the client cancels before its turn is not run.
- `expectNoImports()` of `daravel_test` fails for a directory that is not there; it passed, so a misspelled or renamed folder kept the test green with nothing checked.
