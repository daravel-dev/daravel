### Upgrade notes

- Nothing changes in rate limits, but one choice is yours to make in an existing project: whether the limiters of login, OTP and password reset let an attempt through while the store of the limits is down, as every limit does by default, or refuse it. With `Limit.perMinute(5).by('$email|${request.ip}').failsClosed()` in `bootstrap/app.dart` the answer is 429 with `Retry-After: 1` until the store is back.
