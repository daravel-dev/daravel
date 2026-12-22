### Added

- `Session.isUnavailable`: whether the store of the sessions could not be read for this request, for a page that can do without its session.

### Upgrade notes

- Breaking: while the store of the `redis` or `cache` session driver cannot be read, a request that reads or changes its session gets 503. It ran as a guest's before: a `session.read` route answered as for a guest, and a route of the `web` group ran as one and then failed with a 500 when the session was saved, or replaced the stored session. A page that must answer without its session asks `request.session.isUnavailable` first.
- A `SessionHandler` of your own whose store can be gone should throw a `ServiceUnavailableHttpException` from `read` to get the same: pages that never touch the session are served, the others answer 503. Any other error fails the request with a 500, as before.

### Fixed

- A session that Redis (or the store of the `cache` driver) could not give was taken for an empty one: the request ran as a guest's, and when the store was back by its end, the empty session was saved over the real one and its user was logged out. Now nothing is written and no cookie is set, and a page of the `web` group that never touches the session is served during the outage; before, the save failed it with a 500.
