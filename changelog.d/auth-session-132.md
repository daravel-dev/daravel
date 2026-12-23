### Added

- `daravel_session`: `auth.session` (`AuthenticateSessionMiddleware`), Laravel's `AuthenticateSession`, with every session driver: a session ends once its user has another password, and so does a login with a remember cookie made with the old one. `withSession(authenticateSessions: true)` puts it in the `web` group, as `$middleware->authenticateSessions()` does; `dartisan install session` writes that. Every session guard with a user in the session is compared, a request this device has running already cannot undo the change, and while the users cannot be read the answer is `503`.
- `daravel_session`: `guard.logoutOtherDevices(password)`, Laravel's `Auth::logoutOtherDevices()`: the user is logged out everywhere else. It also gives the user a new remember token, renews the remember cookie of this device and gives its session a new id.

### Changed

- `daravel_session`: with `COMPAT_LARAVEL_VERSION` 12 or later, a new `APP_KEY` no longer ends every "remember me": a remember cookie made with a key in `APP_PREVIOUS_KEYS` still logs its user in. `guard.logout()` removes `password_hash_<guard>` from the session too, and a login never leaves the one of another user there. When a logout of the same browser overtakes a login with "remember me", that login sends no remember cookie. It did, and the cookie logged the user in again.

### Upgrade notes

- Breaking: `daravel_session`, only with `COMPAT_LARAVEL_VERSION` 8 to 11: a remember cookie made with an old password logs nobody in, on any route. Who ticked "remember me" on two devices and changes the password on one logs in again on the other once its session is over. From 12 on it was so already, as in Laravel 12; Laravel 8 to 11 compare it in `AuthenticateSession` only. The setting says how a password hash is written, no longer whether it is compared.
- Breaking: `daravel_session`, only with `COMPAT_LARAVEL_VERSION` 8 to 11: a login stores `password_hash_<guard>` in the session, as it did from 12 on. It is the bare password hash, the form `AuthenticateSession` of Laravel 8 to 11 writes and compares. A Laravel application on the same sessions that runs it now ends a session whose user has changed the password since the login, where it wrote the new hash into it and let the user on.
- `daravel_session`: a new password still ends no session of an existing application until you turn that on: `.withSession(authenticateSessions: true)`. From then on every request with a logged-in session reads its user, and a user who changed the password since their last login logs in once more. Do not name `auth.session` on a web route as well. A Laravel application on the same sessions needs `$middleware->authenticateSessions()` too, and `COMPAT_LARAVEL_VERSION` here set to its version, or to 11 when it is 12 before 12.45. See "After a password change" in the sessions guide.
- `daravel_session`: the new public name `AuthenticateSessionMiddleware`, and the middleware alias `auth.session`, which `withSession()` registers: an alias of your own with that name counts only when it is registered after `withSession()`.

### Fixed

- `dartisan install`: a builder call that is in `bootstrap/app.dart` with other arguments (`.withSession(csrfExcept: [...])`) is not added a second time.
