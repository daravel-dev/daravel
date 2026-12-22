### Added

- `AuthManager.optionalUser({guard})`: the user, for code that also runs where there is nobody to ask. It is null for a guest, without a guard of that name and outside a request; an error of the guard (its store is down) goes on to the caller.

### Upgrade notes

- While a user cannot be read, `Feature.active`, `Feature.activate`, the `feature:` middleware and the other calls without `forScope`, and MCP requests, fail with the guard's error: 503 for a JWT whose denylist is down; a database that is down stays a 500. Flags went on without the user, and MCP answered 200 or 403. Requests without a token go on.
- The observer of daravel_activitylog looks the causer up before a model that logs its changes is written (in `creating`, `updating`, `deleting` and `restoring`), and that causer is the one logged: a user logged in or out by a later observer of the same write does not change it. While the user cannot be read the write fails and nothing is written.
- A `StateError` from inside a guard (a closed connection, a bug in a guard of your own) goes on, a 500, also where the gate, a `throttle` limit without a key of its own, the activity log and the audit of query filters ask for the user. No guard, and no request, still mean no user there.
- New public names: `AuthManager.optionalUser`.

### Fixed

- Feature flags, MCP sessions, the gate and the `throttle` key report an error of the guard where they went on without a user.
- daravel_activitylog looked the causer up after the model's row was written: while the user could not be read, `POST /orders` answered with an error and left the order behind, without an activity, and a client that tried again made a second one. The same held for updates, deletes, restores and `increment`.
- daravel_session (`SESSION_DRIVER=database`) leaves `user_id` as it is in the row of a session when the user cannot be read at the end of the request; it wrote null.
