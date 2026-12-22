### Upgrade notes

- While a user cannot be read, `Feature.active`, `Feature.activate`, the `feature:` middleware and the other calls without `forScope`, and MCP requests, fail with the guard's error: 503 for a JWT whose denylist is down; a database that is down stays a 500. Flags went on without the user, and MCP answered 200 or 403. Requests without a token go on. A guard of your own that throws for a bad token, instead of answering null, now fails these calls too, also on a public route.

### Fixed

- Feature flags and MCP sessions report an error of the guard where they went on without a user.
- daravel_session (`SESSION_DRIVER=database`) leaves `user_id` as it is in the row of a session when the user cannot be read at the end of the request; it wrote null.
