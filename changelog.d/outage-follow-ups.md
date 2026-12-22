### Upgrade notes

- With `APP_MAINTENANCE_DRIVER=cache` on a `redis`, `tiered` or `file` store that cannot be read, the guide's rule now holds: a server keeps the state it read last, and one that starts during the outage answers 503 until it can read the store; before, both answered as up.

### Fixed

- Maintenance mode lifted itself while Redis was down (`APP_MAINTENANCE_DRIVER=cache` on `redis` or `tiered`; the `file` store did the same with an entry it could not read): the lost connection read as "no maintenance", so a site taken down for a migration served requests within a second. It stays down now, and `dartisan up` prints the error instead of `Application is already up.` (#1041).
