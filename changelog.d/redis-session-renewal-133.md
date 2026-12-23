### Added

- `RenewingSessionHandler` in `daravel_session`: a session handler that can extend the life of a session without its payload.

### Changed

- Sessions in Redis (`SESSION_DRIVER=redis`, or `cache` on a Redis store): a request that leaves its session as it found it renews it with one `PEXPIRE` and neither serializes, encrypts nor sends it again. Its lifetime and the rule that an ended session stays ended are as before, and what another request wrote meanwhile stays where it was overwritten. A changed list or map counts as a change, also when it was changed in place. A session encrypted with `SESSION_ENCRYPT` is written each time while `APP_PREVIOUS_KEYS` is set.

### Upgrade notes

- New name in `package:daravel_session/daravel_session.dart`: `RenewingSessionHandler`. An application with a class of that name hides one of the two in its import.
- A Redis user with an ACL needs `+pexpire` for sessions to be renewed without writing them. Without it nothing fails: Redis refuses the first one (a line in `ACL LOG`), and the sessions are written as before.
