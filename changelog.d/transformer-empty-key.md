### Fixed

- Requests: an input transformer sees a value below an empty key under its whole path, as in Laravel: `.password` for `{"": {"password": …}}`, where it saw `password`. So `TrimStringsMiddleware`, which leaves `password` as it is, trims that one.

### Upgrade notes

- An `except` of `TrimStringsMiddleware`, or a transformer of your own, that names a value below an empty key names its whole path now: `.password`, not `password`.
