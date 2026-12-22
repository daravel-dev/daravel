### Fixed

- `sessions.user_id` names the user of a session guard that is not the default one, and a row keeps its user while the guard cannot read them; both were written as null, so a query for a user's sessions missed them.

### Upgrade notes

- New public names: `SessionGuard.sessionKeyOf`, `SessionGuard.isSessionKey`.
