### Added

- `dartisan doctor` notes, in production, an `HTTP_MAX_QUEUE_DELAY` below the 500ms default: since 1.29 it also counts the time queries wait for a pooled database connection, so a threshold chosen for the event loop alone (200ms was the `.env.example` value before 1.29) can answer `503` in short bursts.
- `dartisan upgrade` lists what to check before deploying a new version: an `.env` file that sets `HTTP_MAX_QUEUE_DELAY` below 500ms (upgrading to 1.29 or later) and a test that names the version it leaves beside `daravelVersion` (compared with the version `dart pub upgrade` resolved). The notes read each `.env` as dotenv does (an `.env.*` file over `.env`, as the application reads `.env.<APP_ENV>`), skip a file they cannot read, follow no link into `test/`, and come also when activating the global CLI fails; the global CLI prints them, so run `dartisan self-update` (with `--to=<version>` for a pre-release) before upgrading a project.

### Changed

- `EncryptCookiesMiddleware` without `APP_KEY` names itself, the `web` middleware group and the request's method and route pattern (not the path sent, which can carry a token) in its `ConfigException`: a web route runs the group without naming it since 1.29.

### Fixed

- `Env.duration` refuses a number too large for a duration with an `EnvException` naming the variable (it threw a bare `FormatException`, or overflowed into a wrong duration), and `dartisan doctor` reports server settings and an `APP_PROCESSES` that do not parse as an error instead of stopping (the other process settings with `--production`), and still runs the checks that do not need them.

### Upgrade notes

- `package:dartisan_cli/dartisan_cli.dart` exports `upgradeNotes`: a library that imports it beside another library with that name and uses the name needs a prefix or `hide upgradeNotes`.
- Four applications upgraded to 1.29.0-rc.3 set `HTTP_MAX_QUEUE_DELAY=200ms`; remove it for the 500ms default, or keep it if you measured it under load with the pool waits counted.
