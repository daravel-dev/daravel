### Added

- `AuthManager.optionalUser({guard})`: the user, for code that also runs where there is nobody to ask. It is null for a guest, without a guard of that name and outside a request; an error of the guard (its store is down) goes on to the caller, so that a user who cannot be read is not taken for a guest.

### Upgrade notes

- While a user cannot be read (the store of the JWT denylist, or the database of the guard, is down), `Feature.active`, `Feature.activate`, the `feature:` middleware and the other calls without `forScope` throw the guard's error (503 for a JWT) where they went on with the flags of a guest. Requests without a token go on.
- The observer of daravel_activitylog looks the causer up before a model that logs its changes is written (in `creating`, `updating`, `deleting` and `restoring`), and that causer is the one logged: a user logged in or out by a later observer of the same write does not change it. While the user cannot be read the write fails and nothing is written.
- A `StateError` from inside a guard (a closed connection, a bug in a guard of your own) goes on, a 500, also where the gate, a `throttle` limit without a key of its own, the activity log and the audit of query filters ask for the user: they took it for "no user". No guard, and no request, still mean no user there.
- An MCP request whose user cannot be read fails with the guard's error (503 for a JWT), where `initialize` made a session of a guest and a session of that user answered 403.
- New public names: `AuthManager.optionalUser`.

### Fixed

- Feature flags took a user who could not be read for a guest. `Feature.activate('new-checkout')` by one user while Redis was down stored the flag for the scope that all guests share, and with `PENNANT_STORE=database` it stayed there after Redis was back.
- daravel_activitylog looked the causer up after the model's row was written: while the user could not be read, `POST /orders` answered 503 and left the order behind, without an activity, and a client that tried again made a second one. The same held for updates, deletes, restores and `increment`.
- daravel_mcp bound the session that a user started while they could not be read to no user, so that anybody who knew its id could go on with it, and refused a user's own session with 403 instead of 503.
- daravel_session (`SESSION_DRIVER=database`) wrote `user_id` null into the row of a user's session when the user could not be read at the end of the request, so that code that finds a user's sessions by it missed that one. The row keeps the user it has.
- The gate asked policies and abilities as for a guest when a guard failed with a `StateError`, so that an ability guests have was allowed to a user it is denied to.
