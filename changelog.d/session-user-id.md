### Fixed

- `sessions.user_id` names the user of a session guard when the default guard is none (a token or JWT guard); it was written as null, so a query for a user's sessions missed them.

### Upgrade notes

- New public names: `SessionGuard.sessionKeyOf`, `SessionGuard.isSessionKey`.
