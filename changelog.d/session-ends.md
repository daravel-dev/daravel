### Added

- `CacheRepository.replace(key, value, ttl:)` (`Cache.store().replace`): stores a value only where the key holds one, the opposite of `add`; in one step in the `redis` (`SET ... XX`), `tiered`, `database`, `memory` and `process` stores.

### Changed

- A session that ends while another request runs (a logout, a login that gives it a new id, a row deleted from the store) stays ended: the slower request's session is not saved and its response sets no session or `XSRF-TOKEN` cookie. `request.session.isGone` tells so after the save. This closes the window in the ordinary case, one save at the end of each request. It can stay open where the route calls `session.save()` itself after `regenerate()`, where two guards are logged in and logged out one by one, and with `SESSION_STORE=process` and `CACHE_PROCESS_L1_TTL` above 0.
- `guard.logout()` gives the session a new id and deletes the old one; what else it holds is kept, as before.
- A session that changes its id while a user is logged in leaves an entry at the place of the old id that names the new one, so that of two such requests at once (a form sent twice) both keep the user as a rule. A logout that finds its session moved ends it under the new id, unless a user of another guard is logged in there, and leaves an entry too. An entry is no session to a visitor, and stays until the lifetime of a session is over; in the `sessions` table it is a row without a `user_id`.
- `guard.logout()` replaces the remember token before it ends the session, not after it.
- A session id in the cookie that the store does not know is not used for the new session; the visitor gets a new id.

### Fixed

- `Cache.forget` on the `file` store answers true only to the call that deleted the entry; of two at once both said so.

### Upgrade notes

- Sessions: a server without the changes above to sessions, or a Laravel application on the same store, does not take part in them. `Auth::logout()` alone keeps the session id there, and a slower request can still write the user back; with `$request->session()->invalidate()` after it, as Laravel's guide has it, a logout there still misses a session that a request here has just moved to a new id. Finish a rolling deploy, and call `invalidate()` in such an application.
- New public names: `ReplacingSessionHandler`, `Session.isGone`, `ReplacingCacheStore`, `CacheRepository.replace`. A `SessionHandler` or a `CacheStore` of your own works as it is, with one more read before a save; implement `ReplacingSessionHandler` or `ReplacingCacheStore` to do it in one step.
- `guard.logout()` changes `session.id`, as `session.invalidate()` always did: what you keep under that id elsewhere (a guest's cart, say) must move with it.
- `Session(id: x)` takes another id at `start()` when the store holds no session `x`; read `session.id` after it.
- A session whose lifetime runs out in Redis or the cache while its last request runs is over; that request brought it back before.
- `DatabaseSessionHandler.write` inserts without looking first and updates the row with the same `id` when there is one, so `sessions.id` must be the primary key or unique, as in Laravel's migration and in `CreateSessionsTable`.
