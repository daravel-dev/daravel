### Changed

- The guide says what holds in five places where following it could go wrong. `SESSION_DRIVER` is `database` by default, not `file`. `DARAVEL_NATIVE_CRYPT=false` counts only in the environment of the process, not in `.env`. A rule string with a typo is an error at the first request that reaches it, not at boot. `Role.findOrCreate` without a team set makes a global role and does not throw. The body limits are 1 MiB for JSON and forms and 50 MiB for any other body.
