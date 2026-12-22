### Fixed

- The README of `daravel_test` taught `refreshDatabase(createApp)` with a plain `test(...)`. In a project made by `dartisan new` that migrates the database of `.env`, and what the test writes stays there. It is `refreshDatabase(() => createApp(env: testEnv()))` with `db.test(...)` now, in the testing guide and the parity table too: correct a test you copied from it.
