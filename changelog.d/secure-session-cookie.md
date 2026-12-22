### Changed

- `daravel_session`: without `SESSION_SECURE_COOKIE`, the session and `XSRF-TOKEN` cookies, and the remember-me cookie of the session guard, are `Secure` when `APP_URL` is `https`, in every `APP_ENV`; before, an application that never set it sent its session cookie over plain `http` too, with a warning in production. `dartisan install session` no longer writes `SESSION_SECURE_COOKIE=false`. `null` counts as not set, as in Laravel; it meant `false`. An explicit `true` or `false` stays as it is, and `false` with an `https` `APP_URL` in production keeps the boot warning that fails `dartisan doctor --production` (#844).

### Upgrade notes

- Breaking: `SESSION_SECURE_COOKIE` defaults to `true` when `APP_URL` starts with `https://`. Browsers drop a `Secure` cookie that arrives over plain `http`, so a site people open over `http://` while its `APP_URL` says `https://` starts a new session on every request, its forms answer `419`, and "remember me" does not bring the user back: serve it over `https`, correct `APP_URL`, or set `SESSION_SECURE_COOKIE=false`. A site behind a proxy that terminates TLS is on `https` for the browser and keeps its sessions. An `.env` that `dartisan install session` wrote before 1.31 holds `SESSION_SECURE_COOKIE=false`, which still counts: remove the line in production to get the new default (#844). `SESSION_SECURE_COOKIE=null` meant `false` and now means "not set": write `false` to keep the flag off.

### Fixed

- `SESSION_DOMAIN=null` and `SESSION_HTTP_ONLY=null` mean "not set", as in Laravel, whose `.env.example` holds the first. The cookies were sent with `domain=null`, so that a browser dropped them and every request started a new session, and without `HttpOnly`. `(null)` and a blank value count as not set too.
