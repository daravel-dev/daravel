### Changed

- The `login` limiter of a new project (`dartisan new`) ends with `.failsClosed()`: while the store of the limits is down, a login is answered with 429 and `Retry-After: 1` instead of being let through uncounted.

### Upgrade notes

- In an existing project, end the limiters of your login, OTP and password-reset routes with `.failsClosed()` in `bootstrap/app.dart`: `Limit.perMinute(5).by('$email|${request.ip}').failsClosed()`.
