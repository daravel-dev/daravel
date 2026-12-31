### Added

- `daravel_teobiefy`: `withTeobiefyProfiles(keysFromEnv:, signingKeysFromEnv:)` take a function of the `Env` that gives keys by id, so that they can stand in `.env`: `keysFromEnv: (env) => {'v1': env.string('TEOBIEFY_ENCRYPTION_KEY_V1')}`. `keys:` is made before that file is read, and `Platform.environment` in it gives nothing for a variable that only `.env` has: such a key was left out without a word.

### Upgrade notes

- `daravel_permission`: `assignRole`, `givePermissionTo`, `syncRoles` and `syncPermissions` on a model object whose row has been deleted throw a `ModelNotFoundException` (a 404 in a request) instead of writing rows for it.
- `daravel_test`: `refreshDatabase` takes the fakes of `Mail`, `Notifications`, `Broadcast` and `Storage` out after the test that put them in. A test that relied on the fake of the test before it, or on the files of its `Storage.fake()`, fakes for itself, or in a `setUpAll`, whose fakes stay.
- `daravel_mcp`: `dartisan mcp:app --user=<id>` ends with exit code 1 when nobody has that id, where it served a guest. A client configuration with such an id has to name a user who exists, or leave `--user` out.
- `daravel_teorion`: `.withDefault([from, to])` on `Filter.range` and `Filter.dateRange` takes effect, where it was accepted and did nothing: a listing that declares one is filtered by it when the request names neither end. A default that is no list of two still does nothing there.

### Fixed

- `daravel_permission`: `assignRole` and `givePermissionTo` on a model that has been deleted wrote rows that nobody saw, until the next model got its key, as SQLite gives it again: that one had the role. They throw a `ModelNotFoundException`, as the syncs did for a row deleted meanwhile; Spatie writes nothing there either.
- Supervisor mode: a worker whose event loop stood still for longer than the timeout of a call to the coordinator (another program of the machine starting is enough) no longer gives up an answer that is there already. A rate limit logged `Coordinator service [rateLimiter] did not answer within 50ms.` and let the attempt go uncounted, or refused it where it fails closed; a cache read or a lock of the `process` store failed the same way. Before it gives up, a call takes in what has come meanwhile.
- `daravel_test`: with `refreshDatabase`, `Mail.fake()`, `Notifications.fake()`, `Broadcast.fake()` and `Storage.fake()` of one test no longer stay for the next tests of the file, which then sent nothing and saw the files of others. What a `setUpAll` has faked is there for each of its tests, also after one that fakes it again.
- Broadcasting: a presence channel whose callback returns a set, a lazy list, or a map that holds one, a `DateTime`, an enum or a `BigInt` is admitted with it as `user_info` (a list, the date as JSON has it, the name, the number as a string), where `/broadcasting/auth` answered a bare 500. A value without JSON is a 500 still, as in Laravel, and the log names the channel, the type of the value and what a callback may return.
- `daravel_mcp`: `dartisan mcp:app --user=<id>` with an id nobody has said nothing and served every message as a guest. It names the id and ends; and a message that comes after the user has been deleted is answered with an error, not as a guest's.
- `daravel_mcp`: a batch over HTTP whose session cannot be saved (`logging/setLevel` while the session store is down) is answered call by call, as over a stream: the call that changed the session has failed, those beside it have their results. All of it was a `503`, also calls that had run, and a client that sent the batch again ran them twice. It is a `503` still when nothing else was in it.
- `daravel_teorion`: `Filter.range()` takes its `.alias('v')` (`v_min`, `v_max`; the declared name is read still) and its `.withDefault([100, null])`, and `Filter.dateRange()` its default. They were accepted and did nothing, so such a listing came unfiltered.
